#!/usr/bin/env bash
# Oracle reservable lab — driver. Lock-free reservations (QTY NUMBER RESERVABLE) on Oracle AI Database 26ai Free.
# Everything runs via `docker exec`, so you only need Docker (and python3 on the host to read the change events).
# Three containers: Oracle Database Free (currently 26ai), a single-node Kafka (KRaft) and Kafka Connect with the
# Debezium Oracle connector (3.7.1.Final, LogMiner). Companion to the post on 26ai lock-free reservations.
#
#   SETUP    : APP.STOCK_PLAIN and APP.STOCK_RES, identical except that STOCK_RES.QTY is RESERVABLE. Both have
#              check (qty >= 0) and (ALL) COLUMNS supplemental logging. Rows: 1 widget qty 100000, 2 gadget qty 5.
#              Also ARCHIVELOG, minimal supplemental logging and the connector user c##dbzuser (for CDC);
#              Kafka and Connect are recreated empty. Each non-CDC drill starts from a fresh APP schema.
#   NOWAIT   : a session decrements row 1 and stays open for $HOLD s. Asserted: a second decrement of the same row
#              waits for it on STOCK_PLAIN and returns at once on STOCK_RES; both decrements count.
#   HOTROW   : 8 sessions x 100 transactions, each "qty = qty - 1" on row 1, 20 ms of work, commit. Asserted: on
#              STOCK_RES the slowest session finishes several times sooner than on STOCK_PLAIN (where they queue);
#              both tables end at 99200.
#   CHECK    : gadget, qty 5. Asserted: the check constraint is enforced at the UPDATE, against the pending
#              reservations: with another session's -3 pending, a -3 fails at once with ORA-02290 and a -2 works;
#              another session's pending +4 doesn't count (-7 fails), the session's own pending +4 does (-7 works).
#   READ     : asserted: after its own uncommitted -3 a session still reads qty 5 (its pending reservation is in the
#              journal table, visible only to itself); after COMMIT it reads 2.
#   RULES    : asserted: "qty = 7" fails with ORA-55746 (only + or -); updating QTY and NAME in one statement fails
#              with ORA-55735; updating NAME, or SELECT ... FOR UPDATE, on a row with a pending reservation doesn't wait.
#   DELETE   : a pending reservation on the row. Asserted: DELETE of the row fails with ORA-55754 after a short wait,
#              before the holder ends, with or without DDL_LOCK_TIMEOUT; ALTER TABLE ... ADD fails with ORA-00054
#              at once (and waits DDL_LOCK_TIMEOUT when it is set), as for any table with an open transaction.
#   OVERHEAD : one session, 2,000 "update; commit" on each table. Asserted: a reservable update writes more redo per
#              transaction than a normal one (and takes longer, printed).
#   CDC      : a Debezium connector on both tables. Asserted: the snapshot has both; a committed decrement on
#              STOCK_PLAIN arrives; on STOCK_RES a committed decrement AND an INSERT of a new row produce NO event,
#              the task stays RUNNING, and the Connect log has "An unsupported operation detected for table" WARNs.
#              Capturing the journal table SYS_RESERVJRNL_<id> instead delivers each committed reservation as a
#              create + delete pair that carries the delta.
#
#   ./run.sh up         # start the three containers (first run pulls ~7 GB of images)
#   ./run.sh setup      # ARCHIVELOG, users, tables; empty Kafka + Connect (resets the lab; safe to rerun)
#   ./run.sh nowait | hotrow | check | read | rules | delete | overhead | cdc
#   ./run.sh all        # every drill
#   ./run.sh sql        # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-reservable-lab
K=kafka-reservable-lab
W=connect-reservable-lab
export LAB_PORT="${LAB_PORT:-1521}"
APP="app/App_Passw0rd1@localhost:1521/FREEPDB1"
HOLD=15

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
app_sql() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$APP" 2>&1 || true; }
app_val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | app_sql | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | head -1; }
sig() { printf '%s\n' "$1" | tr -d '\r' | grep -o "$2=[^ ]*" | head -1 | cut -d= -f2- || true; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

# bg <name>: run the script on stdin as APP in the background; output + elapsed ms in /tmp/<name>.out
bg() {
  docker exec -i "$C" bash -c "cat > /tmp/$1.sql; rm -f /tmp/$1.out"
  docker exec -d "$C" bash -c "s=\$(date +%s%N); sqlplus -s -L $APP @/tmp/$1.sql > /tmp/$1.out 2>&1; echo ELAPSED_MS=\$(( (\$(date +%s%N) - s) / 1000000 )) >> /tmp/$1.out"
}
out() { docker exec "$C" cat "/tmp/$1.out" 2>/dev/null || true; }
wait_for() {  # wait_for <name> <marker> [seconds]
  for _ in $(seq 1 "${3:-120}"); do docker exec "$C" grep -q "$2" "/tmp/$1.out" 2>/dev/null && return 0; sleep 1; done
  out "$1" | tail -20; die "session $1 never printed $2"
}
ms() { wait_for "$1" ELAPSED_MS "${2:-120}"; out "$1" | grep -oE 'ELAPSED_MS=[0-9]+' | cut -d= -f2; }
# holder <name> <statement> [seconds] [commit|rollback]: run it, say READY, sit idle with the transaction open, end it
holder() {
  printf "set feedback on\n%s;\nprompt READY\nhost sleep %s\n%s;\nexit\n" "$2" "${3:-$HOLD}" "${4:-rollback}" | bg "$1"
  wait_for "$1" READY 60
}
# timed <statements>: run them in a new APP session; prints the output and the session's elapsed ms (last line)
timed() { printf "set feedback on\n%s\nrollback;\nexit\n" "$1" | bg t; ms t 120 >/dev/null; out t; }
elapsed() { printf '%s\n' "$1" | grep -oE 'ELAPSED_MS=[0-9]+' | cut -d= -f2; }

app_reset() {
  local m; m=$(run_sys < scripts/app.sql 2>&1 || true)
  [ "$(sig "$m" TABLES)" = "2" ] || die "expected 2 APP tables: $m"
  JOURNAL=$(sig "$m" JOURNAL); [ -n "$JOURNAL" ] || die "expected a SYS_RESERVJRNL_ table for STOCK_RES: $m"
  [ "$(sig "$m" RESERVABLE)" = "QTY" ] || die "expected STOCK_RES.QTY to be reservable: $m"
}

rest() { # rest <METHOD> <path> [json]
  if [ $# -ge 3 ]; then
    docker exec -i "$W" curl -s -X "$1" -H 'Content-Type: application/json' "localhost:8083$2" -d @- <<<"$3"
  else
    docker exec "$W" curl -s -X "$1" "localhost:8083$2"
  fi
}
wait_connect() {
  for _ in $(seq 1 60); do rest GET / 2>/dev/null | grep -q '"version"' && return 0; sleep 3; done
  die "Kafka Connect REST API did not come up"
}
task_state() { rest GET "/connectors/$1/status" | grep -o '"tasks":\[{"id":0,"state":"[A-Z]*"' | grep -o '[A-Z]*"$' | tr -d '"' || true; }
wait_task() {
  local s=""
  for _ in $(seq 1 30); do s=$(task_state "$1"); [ "$s" = "$2" ] && return 0; sleep 3; done
  die "connector $1: expected task state $2, got '${s:-none}'"
}
register() { # register <name> <table.include.list>
  rest POST /connectors "{\"name\":\"$1\",\"config\":{
    \"connector.class\":\"io.debezium.connector.oracle.OracleConnector\",\"tasks.max\":\"1\",
    \"database.hostname\":\"oracle\",\"database.port\":\"1521\",\"database.user\":\"c##dbzuser\",
    \"database.password\":\"dbz\",\"database.dbname\":\"FREE\",\"database.pdb.name\":\"FREEPDB1\",
    \"topic.prefix\":\"$1\",\"table.include.list\":\"$2\",
    \"schema.history.internal.kafka.bootstrap.servers\":\"kafka:9092\",
    \"schema.history.internal.kafka.topic\":\"$1.history\"}}" >/dev/null
  wait_task "$1" RUNNING
}
# events <topic> <min events> [seconds]: one line per event: op before.ID/QTY -> after (all columns, compact JSON)
events() {
  local o="" n=0
  for _ in $(seq 1 "$(( ${3:-60} / 6 ))"); do
    o=$(docker exec "$K" /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server kafka:9092 --topic "$1" \
      --from-beginning --timeout-ms 6000 2>/dev/null | python3 -c '
import sys, json
for l in sys.stdin:
    try: e = json.loads(l)
    except ValueError: continue
    if not e: continue
    c = lambda r: json.dumps(r, separators=(",", ":")) if r else "null"
    print("op=%s %s -> %s" % (e.get("op"), c(e.get("before")), c(e.get("after"))))' || true)
    n=$(printf '%s' "$o" | grep -c '^op=' || true)
    [ "$n" -ge "$2" ] && break
  done
  printf '%s\n' "$o"
}

cmd_up() { docker compose up -d; wait_healthy; wait_connect; }

cmd_setup() {
  wait_healthy
  echo ">> ARCHIVELOG + minimal supplemental logging (bounces the instance the first time)..."
  local m; m=$(run_sys < scripts/archivelog.sql 2>&1 || true)
  [ "$(sig "$m" LOGMODE)" = "ARCHIVELOG" ] || die "expected ARCHIVELOG mode: $m"
  [ "$(sig "$m" SUPMIN)" = "YES" ] || die "expected minimal supplemental logging"
  echo ">> The connector's LogMiner user and the APP tables..."
  run_sys < scripts/dbzuser.sql >/dev/null 2>&1 || true
  app_reset
  echo "   STOCK_RES.QTY is RESERVABLE; journal table: $JOURNAL"
  echo ">> Fresh, empty Kafka and Kafka Connect..."
  docker compose up -d --force-recreate kafka connect >/dev/null 2>&1
  wait_connect
  echo ">> Setup complete."
}

# ----------------------------------------------------------------------------------------------------------- NOWAIT
cmd_nowait() {
  echo "== NOWAIT: two sessions decrement the same row; the first stays open for $HOLD s"
  local o p r
  holder h "update stock_plain set qty = qty - 1 where id = 1" "$HOLD" commit
  o=$(timed "update stock_plain set qty = qty - 1 where id = 1;
commit;"); p=$(elapsed "$o"); ms h >/dev/null
  echo "   STOCK_PLAIN: the second decrement took $p ms"
  [ "$p" -ge 8000 ] || die "expected the second decrement on STOCK_PLAIN to wait for the first"
  ok "STOCK_PLAIN: it waited for the first transaction (row lock)"
  holder h "update stock_res set qty = qty - 1 where id = 1" "$HOLD" commit
  o=$(timed "update stock_res set qty = qty - 1 where id = 1;
commit;"); r=$(elapsed "$o"); ms h >/dev/null
  echo "   STOCK_RES:   the second decrement took $r ms"
  [ "$r" -lt 3000 ] || die "expected the second decrement on STOCK_RES not to wait"
  ok "STOCK_RES: it didn't wait"
  [ "$(app_val "select qty from stock_plain where id = 1;")" = 99998 ] || die "STOCK_PLAIN should be 99998"
  [ "$(app_val "select qty from stock_res where id = 1;")" = 99998 ] || die "STOCK_RES should be 99998"
  ok "both tables at 99998: both decrements counted"
}

# ----------------------------------------------------------------------------------------------------------- HOTROW
cmd_hotrow() {
  echo "== HOTROW: 8 sessions x 100 transactions on row 1 (qty - 1, 20 ms of work, commit)"
  local t i list mx
  for t in stock_plain stock_res; do
    for i in 1 2 3 4 5 6 7 8; do
      printf "begin for k in 1..100 loop update %s set qty = qty - 1 where id = 1; dbms_session.sleep(0.02); commit; end loop; end;\n/\nexit\n" "$t" | bg "w$i"
    done
    list=$(for i in 1 2 3 4 5 6 7 8; do ms "w$i" 300; done | sort -n)
    out w1 | grep -q 'ORA-' && die "a worker failed: $(out w1 | grep ORA- | head -1)"
    mx=$(printf '%s\n' "$list" | tail -1)
    echo "   $t: per-session elapsed ms: $(printf '%s ' $list)"
    eval "MAX_$t=$mx"
  done
  # shellcheck disable=SC2154
  [ $(( MAX_stock_res * 3 )) -lt "$MAX_stock_plain" ] || die "expected STOCK_RES to finish several times sooner"
  ok "slowest session: $(( (MAX_stock_plain + 500) / 1000 )) s on STOCK_PLAIN (they queue), $(( (MAX_stock_res + 500) / 1000 )) s on STOCK_RES"
  [ "$(app_val "select qty from stock_plain where id = 1;")" = 99200 ] || die "STOCK_PLAIN should be 99200"
  [ "$(app_val "select qty from stock_res where id = 1;")" = 99200 ] || die "STOCK_RES should be 99200"
  ok "both tables at 99200: no lost updates"
}

# ------------------------------------------------------------------------------------------------------------ CHECK
cmd_check() {
  echo "== CHECK: gadget (row 2), qty 5, check (qty >= 0)"
  local o
  holder h "update stock_res set qty = qty - 3 where id = 2" 20
  o=$(timed "update stock_res set qty = qty - 3 where id = 2;")
  printf '%s\n' "$o" | grep -q 'ORA-02290' || die "expected ORA-02290 for -3 with another -3 pending: $o"
  [ "$(elapsed "$o")" -lt 3000 ] || die "expected ORA-02290 at once"
  ok "another session's -3 pending: a -3 fails at once with ORA-02290 (5 - 3 - 3 < 0), at the UPDATE, not at COMMIT"
  o=$(timed "update stock_res set qty = qty - 2 where id = 2;")
  printf '%s\n' "$o" | grep -q '1 row updated' || die "expected -2 to work: $o"
  ok "a -2 works (5 - 3 - 2 = 0)"
  ms h 60 >/dev/null
  holder h "update stock_res set qty = qty + 4 where id = 2" 20
  o=$(timed "update stock_res set qty = qty - 7 where id = 2;")
  printf '%s\n' "$o" | grep -q 'ORA-02290' || die "expected ORA-02290: another session's pending +4 shouldn't count: $o"
  ok "another session's +4 pending doesn't count: a -7 fails with ORA-02290"
  o=$(timed "update stock_res set qty = qty + 4 where id = 2;
update stock_res set qty = qty - 7 where id = 2;")
  [ "$(printf '%s\n' "$o" | grep -c '1 row updated')" = 2 ] || die "expected the session's own +4 to count: $o"
  ok "the session's own +4 does count: +4 then -7 works"
  ms h 60 >/dev/null
  [ "$(app_val "select qty from stock_res where id = 2;")" = 5 ] || die "gadget should be back at 5"
}

# ------------------------------------------------------------------------------------------------------------- READ
cmd_read() {
  echo "== READ: a session reads the row after its own uncommitted decrement"
  local o
  o=$(timed "set heading off pages 0
update stock_res set qty = qty - 3 where id = 2;
select 'BEFORE_COMMIT=' || qty from stock_res where id = 2;
select 'JOURNAL_OWN=' || count(*) from $JOURNAL;
commit;
select 'AFTER_COMMIT=' || qty from stock_res where id = 2;
select 'JOURNAL_AFTER=' || count(*) from $JOURNAL;")
  echo "   $(sig "$o" BEFORE_COMMIT | sed 's/^/before commit: qty=/')   $(sig "$o" AFTER_COMMIT | sed 's/^/after commit: qty=/')"
  [ "$(sig "$o" BEFORE_COMMIT)" = 5 ] || die "expected the session to still read 5 after its own -3: $o"
  ok "after its own -3 the session still reads 5: its pending reservation isn't applied to the row"
  [ "$(sig "$o" JOURNAL_OWN)" = 1 ] || die "expected the session's reservation in $JOURNAL: $o"
  ok "it's a row in $JOURNAL, visible to this session only"
  [ "$(sig "$o" AFTER_COMMIT)" = 2 ] || die "expected 2 after commit: $o"
  [ "$(sig "$o" JOURNAL_AFTER)" = 0 ] || die "expected the journal row to be gone after commit: $o"
  ok "after COMMIT it reads 2, and the journal row is gone"
  holder h "update stock_res set qty = qty - 1 where id = 2" 10
  [ "$(app_val "select count(*) from $JOURNAL;")" = 0 ] || die "another session's reservation shouldn't be visible"
  ok "another session's pending reservation isn't visible in the journal table either"
  ms h 30 >/dev/null
}

# ------------------------------------------------------------------------------------------------------------ RULES
cmd_rules() {
  echo "== RULES: what a reservable column accepts"
  local o
  o=$(timed "update stock_res set qty = 7 where id = 1;")
  printf '%s\n' "$o" | grep -q 'ORA-55746' || die "expected ORA-55746: $o"
  ok "qty = 7: ORA-55746 (only + or - on a reservable column)"
  o=$(timed "update stock_res set qty = qty - 1, name = 'x' where id = 1;")
  printf '%s\n' "$o" | grep -q 'ORA-55735' || die "expected ORA-55735: $o"
  ok "qty and name in one UPDATE: ORA-55735"
  holder h "update stock_res set qty = qty - 1 where id = 1" 15
  o=$(timed "update stock_res set name = 'renamed' where id = 1;")
  printf '%s\n' "$o" | grep -q '1 row updated' && [ "$(elapsed "$o")" -lt 3000 ] || die "expected the NAME update not to wait: $o"
  ok "an UPDATE of NAME on a row with a pending reservation: no wait ($(elapsed "$o") ms)"
  o=$(timed "select qty from stock_res where id = 1 for update;")
  [ "$(elapsed "$o")" -lt 3000 ] || die "expected SELECT FOR UPDATE not to wait: $o"
  ok "SELECT ... FOR UPDATE of that row: no wait ($(elapsed "$o") ms)"
  ms h 30 >/dev/null
}

# ----------------------------------------------------------------------------------------------------------- DELETE
cmd_delete() {
  echo "== DELETE: another session has a reservation pending on the row for 20 s"
  local o e
  for x in "" "alter session set ddl_lock_timeout = 10;"; do
    holder h "update stock_res set qty = qty - 1 where id = 1" 20
    o=$(timed "$x
delete from stock_res where id = 1;"); e=$(elapsed "$o")
    printf '%s\n' "$o" | grep -q 'ORA-55754' || die "expected ORA-55754: $o"
    [ "$e" -lt 15000 ] || die "expected ORA-55754 before the holder ended (took $e ms)"
    ok "DELETE${x:+ with DDL_LOCK_TIMEOUT = 10}: ORA-55754 after $e ms, while the reservation was still open"
    ms h 60 >/dev/null
  done
  holder h "update stock_res set qty = qty - 1 where id = 1" 20
  o=$(timed "alter table stock_res add (note varchar2(10));"); e=$(elapsed "$o")
  printf '%s\n' "$o" | grep -q 'ORA-00054' && [ "$e" -lt 3000 ] || die "expected ORA-00054 at once: $o"
  ok "ALTER TABLE ... ADD: ORA-00054 at once ($e ms), as for any table with an open transaction"
  o=$(timed "alter session set ddl_lock_timeout = 5;
alter table stock_res add (note varchar2(10));"); e=$(elapsed "$o")
  printf '%s\n' "$o" | grep -q 'ORA-00054' && [ "$e" -ge 4500 ] || die "expected ORA-00054 after DDL_LOCK_TIMEOUT: $o"
  ok "with DDL_LOCK_TIMEOUT = 5 it waits for it ($e ms), then ORA-00054"
  ms h 60 >/dev/null
}

# --------------------------------------------------------------------------------------------------------- OVERHEAD
cmd_overhead() {
  echo "== OVERHEAD: one session, 2,000 x (update row 1 by -1; commit) per table, no contention"
  local o rp rr
  o=$(printf '%s\n' "set serveroutput on feedback off
declare
  procedure run(t varchar2) is r0 number; r1 number; t0 number; begin
    select m.value into r0 from v\$mystat m join v\$statname n using (statistic#) where n.name = 'redo size';
    t0 := dbms_utility.get_time;
    for k in 1..2000 loop execute immediate 'update ' || t || ' set qty = qty - 1 where id = 1'; commit; end loop;
    select m.value into r1 from v\$mystat m join v\$statname n using (statistic#) where n.name = 'redo size';
    dbms_output.put_line(upper(t) || '_MS=' || (dbms_utility.get_time - t0) * 10 || ' ' || upper(t) || '_REDO=' || round((r1 - r0) / 2000));
  end;
begin run('stock_plain'); run('stock_res'); end;
/" | app_sql)
  rp=$(sig "$o" STOCK_PLAIN_REDO); rr=$(sig "$o" STOCK_RES_REDO)
  echo "   STOCK_PLAIN: $(sig "$o" STOCK_PLAIN_MS) ms, $rp bytes of redo per transaction"
  echo "   STOCK_RES:   $(sig "$o" STOCK_RES_MS) ms, $rr bytes of redo per transaction"
  [ -n "$rp" ] && [ -n "$rr" ] && [ "$rr" -gt "$rp" ] || die "expected more redo per transaction on STOCK_RES: $o"
  ok "a reservable update writes more redo (the journal row goes in, then out at commit)"
}

# -------------------------------------------------------------------------------------------------------------- CDC
cmd_cdc() {
  echo "== CDC: Debezium (LogMiner) on STOCK_PLAIN and STOCK_RES"
  local e n w
  register res "APP.STOCK_PLAIN,APP.STOCK_RES"
  events res.APP.STOCK_RES 2 >/dev/null; events res.APP.STOCK_PLAIN 2 >/dev/null
  ok "snapshot: both tables, 2 rows each"
  app_sql >/dev/null <<'SQL'
update stock_res set qty = qty - 5 where id = 1;
commit;
insert into stock_res values (3, 'gizmo', 50);
commit;
update stock_plain set qty = qty - 5 where id = 1;
commit;
SQL
  e=$(events res.APP.STOCK_PLAIN 3 90)
  printf '%s\n' "$e" | grep -q '^op=u .*"QTY":100000.* -> .*"QTY":99995' || die "expected the STOCK_PLAIN update: $e"
  ok "STOCK_PLAIN: the committed decrement arrived (op=u, QTY 100000 -> 99995)"
  sleep 10
  e=$(events res.APP.STOCK_RES 3 12)
  n=$(printf '%s\n' "$e" | grep -c '^op=' || true)
  echo "   STOCK_RES events: $(printf '%s\n' "$e" | sed 's/^op=\([a-z]\).*"ID":\([0-9]*\).*/\1:\2/' | tr '\n' ' ')"
  [ "$n" = 2 ] || die "expected only the 2 snapshot events on STOCK_RES, got $n: $e"
  [ "$(app_val "select qty from stock_res where id = 1;")" = 99995 ] || die "Oracle should show 99995"
  [ "$(app_val "select count(*) from stock_res;")" = 3 ] || die "Oracle should have 3 rows"
  ok "STOCK_RES: in Oracle QTY is 99995 and row 3 exists; in Kafka, nothing after the snapshot"
  [ "$(task_state res)" = RUNNING ] || die "expected the task to be RUNNING"
  w=$(docker logs "$W" 2>&1 | grep -c "An unsupported operation detected for table 'FREEPDB1.APP.STOCK_RES'" || true)
  [ "${w:-0}" -ge 2 ] || die "expected Debezium's 'unsupported operation' WARNs for STOCK_RES"
  ok "the task is RUNNING; the only signal: $w WARNs 'An unsupported operation detected for table ...STOCK_RES' in the Connect log"
  register jr "APP.STOCK_RES,APP.$JOURNAL"
  events "jr.APP.STOCK_RES" 3 >/dev/null
  app_sql >/dev/null <<'SQL'
update stock_res set qty = qty - 4 where id = 1;
commit;
SQL
  e=$(events "jr.APP.$JOURNAL" 2 90)
  printf '%s\n' "$e" | grep -q '^op=c .*"ID":1,"QTY_OP":"-","QTY_RESERVED":4' || die "expected a journal create with the delta: $e"
  printf '%s\n' "$e" | grep -q '^op=d .*"QTY_RESERVED":4' || die "expected the journal delete: $e"
  ok "capturing $JOURNAL: the committed -4 arrives as a create (ID 1, QTY_OP -, QTY_RESERVED 4) and a delete"
}

cmd_all() {
  local d
  cmd_setup
  for d in nowait hotrow check read rules delete overhead; do app_reset; "cmd_$d"; done
  cmd_setup; cmd_cdc
  echo; echo ">> ALL DRILLS PASSED ($(printf 'set heading off pages 0\nselect version_full from v$instance;\nexit\n' | run_sys | tr -d ' \r\n'))"
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  nowait|hotrow|check|read|rules|delete|overhead) wait_healthy; app_reset; "cmd_$1" ;;
  cdc) cmd_setup; cmd_cdc ;;
  all) cmd_all ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,40p' "$0"; exit 1 ;;
esac
