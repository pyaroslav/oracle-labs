#!/usr/bin/env bash
# Debezium initial-snapshot lab (Oracle connector, LogMiner) — driver. Everything runs via `docker exec`, so you only
# need Docker (and python3 on the host to summarise the change events).
# Three containers: Oracle Database Free (currently 26ai), a single-node Kafka (KRaft) and Kafka Connect with the
# Debezium Oracle connector (3.7.1.Final). Every drill starts from the same tables and registers its own connector with
# the DEFAULT settings except the ones it names.
#
# A real first snapshot takes hours. Here 200,000 rows take seconds, so the drills that need something to happen DURING
# the snapshot freeze the Connect container (`docker pause`) once the first rows are in Kafka, do it, and unfreeze.
#
#   OPENTX     : a session updates row 1, inserts row 900001 and leaves the transaction open; the connector is
#                registered and takes its snapshot; the session updates row 3 and commits. Asserted: in Oracle all
#                three changes; in Kafka only the last one. Rows 1 and 900001 never arrive, the connector stays
#                RUNNING, and the only trace is an INFO line, "No in-progress transactions will be captured."
#                V$TRANSACTION lists the transaction as older than the snapshot's SCN while it is still open.
#   BOUNDARY   : the same with internal.log.mining.transaction.snapshot.boundary.mode=transaction_view_only.
#                Asserted: all three changes arrive. Without the internal. prefix the setting is ignored.
#   DDL        : frozen while ORDERS is being read and SHIPMENTS waits. Asserted: DROP COLUMN, TRUNCATE and
#                ADD column on ORDERS get ORA-00054 (the connector's ROW SHARE lock); CREATE INDEX works and does no
#                harm; ADD SUPPLEMENTAL LOG DATA on SHIPMENTS works and the snapshot then fails with ORA-01466; a
#                restart sends every row again from the start.
#   UNDO       : a 25 MB undo tablespace, UNDO_RETENTION 10 s. Asserted: frozen 60 s with no changes, the snapshot
#                completes; frozen for a few seconds of heavy updates, it fails with ORA-01555.
#   PURGE      : frozen, a few log switches, RMAN 'delete archivelog all'. Asserted: the snapshot finishes, then
#                streaming fails: "do not contain the offset scn ... Please perform a new snapshot". A restart either
#                takes the whole snapshot again or refuses ("no longer available on the server"), and then
#                snapshot.mode=when_needed takes it.
#   EXTENDED   : snapshot.locking.mode=extended. Asserted: an idle open transaction on the table fails the snapshot
#                with ORA-00054 after 10 s, and another writer queues meanwhile; on a free table, a writer waits until
#                the table has been read.
#   INCREMENTAL: snapshot.mode=no_data + an incremental snapshot through the signal table. Asserted: a transaction open
#                at the start is STILL lost; a second signal after it ends delivers the row; a task restart halfway
#                resumes instead of starting again. Prints the rows per second at the default chunk size (1024).
#
#   ./run.sh up          # start the three containers (first run pulls ~7 GB of images)
#   ./run.sh all         # every drill, each from setup
#   ./run.sh opentx | boundary | ddl | undo | purge | extended | incremental
#   ./run.sh sql         # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-debezium-snapshot-lab
K=kafka-debezium-snapshot-lab
W=connect-debezium-snapshot-lab
export LAB_PORT="${LAB_PORT:-1521}"
APP="app/App_Passw0rd1@localhost:1521/FREEPDB1"
N=200000
BOUNDARY=log.mining.transaction.snapshot.boundary.mode

TMP=$(mktemp -d)
cleanup() { docker unpause "$W" >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
pdb_sql() { { printf 'alter session set container = FREEPDB1;\nset heading off feedback off pages 0 lines 200\n'; cat; printf '\nexit\n'; } | run_sys; }
app_sql() { { printf 'set heading off feedback off pages 0 lines 300\n'; cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$APP" 2>&1 || true; }
app_val() { printf '%s\n' "$1" | app_sql | grep -v '^$' | head -1; }
sig() { printf '%s\n' "$1" | tr -d '\r' | grep -o "$2=[^ ]*" | head -1 | cut -d= -f2- || true; }
ora() { printf '%s\n' "$1" | grep -oE 'ORA-[0-9]{5}' | head -1 || true; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

rest() { # rest <METHOD> <path> [json]
  if [ $# -ge 3 ]; then
    docker exec -i "$W" curl -s -X "$1" -H 'Content-Type: application/json' "localhost:8083$2" -d @- <<<"$3"
  else
    docker exec "$W" curl -s -X "$1" "localhost:8083$2"
  fi
}
wait_connect() {
  for _ in $(seq 1 60); do
    if rest GET / 2>/dev/null | grep -q '"version"'; then return 0; fi
    sleep 3
  done
  die "Kafka Connect REST API did not come up"
}
task_state() { rest GET "/connectors/$1/status" | grep -o '"tasks":\[{"id":0,"state":"[A-Z]*"' | grep -o '[A-Z]*"$' | tr -d '"' || true; }
wait_task() { # wait_task <name> <STATE> [seconds]
  local s=""
  for _ in $(seq 1 "$(( ${3:-120} / 2 ))"); do
    s=$(task_state "$1"); [ "$s" = "$2" ] && return 0
    sleep 2
  done
  die "connector $1: expected task state $2, got '${s:-none}'"
}

# register <name> <table.include.list> [extra "key":"value" pairs]: the documented minimum config + the extras.
register() {
  local n=$1 t=$2 x=${3:-}
  SINCE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  rest POST /connectors "{\"name\":\"$n\",\"config\":{
    \"connector.class\":\"io.debezium.connector.oracle.OracleConnector\",\"tasks.max\":\"1\",
    \"database.hostname\":\"oracle\",\"database.port\":\"1521\",\"database.user\":\"c##dbzuser\",
    \"database.password\":\"dbz\",\"database.dbname\":\"FREE\",\"database.pdb.name\":\"FREEPDB1\",
    \"topic.prefix\":\"$n\",\"table.include.list\":\"$t\",
    \"schema.history.internal.kafka.bootstrap.servers\":\"kafka:9092\",
    \"schema.history.internal.kafka.topic\":\"$n.history\"${x:+,$x}}}" >/dev/null
}
clog()      { docker logs --since "$SINCE" "$W" 2>&1; }
inlog()     { clog | grep -E -- "$1" >/dev/null; }  # not grep -q: it would close the pipe and trip pipefail
wait_log()  { # wait_log <pattern> [seconds]: wait for a line in the Connect log since the last register
  for _ in $(seq 1 "$(( ${2:-180} / 2 ))"); do
    if inlog "$1"; then return 0; fi
    sleep 2
  done
  die "not in the Connect log after ${2:-180} s: $1"
}
offset_end() { docker exec "$K" /opt/kafka/bin/kafka-get-offsets.sh --bootstrap-server kafka:9092 --topic "$1" 2>/dev/null | cut -d: -f3 | head -1; }
wait_events() { # wait_events <topic> <at least> [seconds]
  local n=0
  for _ in $(seq 1 "$(( ${3:-240} / 3 ))"); do
    n=$(offset_end "$1" || true); [ "${n:-0}" -ge "$2" ] && return 0
    sleep 2
  done
  die "$1: expected at least $2 events, got ${n:-0}"
}
# topic <name> [ids...]: summary line + the events of those IDs
topic() {
  local t=$1; shift
  docker exec "$K" /opt/kafka/bin/kafka-console-consumer.sh --bootstrap-server kafka:9092 --topic "$t" --from-beginning \
    --timeout-ms 8000 --property print.key=true --property key.separator='|' 2>/dev/null | python3 scripts/ev.py "$@"
}
drop_conn() { rest DELETE "/connectors/$1" >/dev/null; sleep 2; }

# freeze <name> <tables> [extras]: register, and pause Connect as soon as the first ORDERS rows are in Kafka.
freeze() {
  local b=0 n
  register "$@"
  for _ in $(seq 1 600); do
    b=$(docker exec "$K" sh -c "cat /tmp/kafka-logs/$1.APP.ORDERS-0/*.log 2>/dev/null | wc -c" || true)
    [ "${b:-0}" -gt 0 ] && break
    sleep 0.05
  done
  docker pause "$W" >/dev/null
  n=$(offset_end "$1.APP.ORDERS")
  { [ "${n:-0}" -gt 0 ] && [ "$n" -lt $((N - 20000)) ]; } || die "wanted to freeze mid-export, but ${n:-0} of $N rows were already sent"
  echo "   frozen with $n of $N ORDERS rows in Kafka"
}
thaw() { docker unpause "$W" >/dev/null; }

# An APP session kept open on fd 7: tx_begin, then tx '<sql>' as often as needed, then tx_end.
tx_begin() { mkfifo "$TMP/tx" 2>/dev/null || true; docker exec -i "$C" sqlplus -s -L "$APP" <"$TMP/tx" >"$TMP/tx.out" 2>&1 & exec 7>"$TMP/tx"; }
tx()       { printf '%s\n' "$1" >&7; }
open_txs() { pdb_sql <<<"select 'TX=' || count(*) from v\$transaction t join v\$session s on s.saddr = t.ses_addr where s.username = 'APP';"; }
wait_tx()  { # wait until APP has <n> open transactions
  local m=""
  for _ in $(seq 1 30); do m=$(sig "$(open_txs)" TX); [ "$m" = "$1" ] && return 0; sleep 1; done
  die "expected $1 open APP transaction(s), got '$m': $(cat "$TMP/tx.out")"
}
tx_end()   { tx exit; exec 7>&-; wait; if grep -q ORA- "$TMP/tx.out"; then die "open-transaction session: $(cat "$TMP/tx.out")"; fi; }

signal() { # signal <id>: ask for an incremental snapshot of ORDERS
  app_sql >/dev/null <<SQL
insert into debezium_signal values ('$1', 'execute-snapshot', '{"data-collections":["FREEPDB1.APP.ORDERS"],"type":"incremental"}');
commit;
SQL
}

cmd_up() { docker compose up -d; wait_healthy; wait_connect; }

cmd_setup() {
  wait_healthy >/dev/null
  local m
  docker unpause "$W" >/dev/null 2>&1 || true
  docker compose stop connect kafka >/dev/null 2>&1
  m=$(run_sys < scripts/archivelog.sql 2>&1 || true)
  [ "$(sig "$m" LOGMODE)" = "ARCHIVELOG" ] || die "expected ARCHIVELOG mode: $m"
  [ "$(sig "$m" SUPMIN)" = "YES" ] || die "expected minimal supplemental logging"
  docker exec -i "$C" rman target / >/dev/null <<<"delete noprompt archivelog all;"
  run_sys < scripts/dbzuser.sql >/dev/null 2>&1 || true
  m=$(run_sys < scripts/app.sql 2>&1 || true)
  { [ "$(sig "$m" ROWS)" = "$N" ] && [ "$(sig "$m" SHIP)" = "1000" ]; } || die "setup: $m"
  docker compose up -d --force-recreate kafka connect >/dev/null 2>&1
  wait_connect
  echo ">> Setup: ORDERS $N rows, SHIPMENTS 1000 rows, empty Kafka and Connect."
}

# The shared part of OPENTX and BOUNDARY. Sets OUT (the topic summary).
straddle() { # straddle <connector> [extras]
  app_sql >/dev/null <<'SQL'
delete from orders where id = 900001;
update orders set status = 'NEW' where id <= 10;
commit;
SQL
  tx_begin
  tx "update orders set status = 'CHANGED' where id = 1;"
  tx "insert into orders values (900001, 'NEWCUST', 'CHANGED', 'x');"
  wait_tx 1
  register "$1" APP.ORDERS "${2:-}"
  wait_log 'Starting streaming'
  # the check from the post: transactions older than the snapshot SCN that are still open
  SCN=$(clog | grep -oE 'AS OF SCN [0-9]+' | tail -1 | grep -oE '[0-9]+$' || true)
  OLD=$(pdb_sql <<<"select 'OLD=' || count(*) || ' START_SCN=' || min(t.start_scn) from v\$transaction t join v\$session s on s.saddr = t.ses_addr where t.start_scn < $SCN;")
  [ "$(sig "$OLD" OLD)" = "1" ] || die "expected one transaction older than the snapshot SCN $SCN: $OLD"
  echo "   snapshot SCN $SCN; V\$TRANSACTION lists one older open transaction, START_SCN $(sig "$OLD" START_SCN)"
  tx "update orders set status = 'CHANGED' where id = 3;"
  tx "commit;"
  wait_tx 0; tx_end
  app_sql >/dev/null <<<"update orders set status = 'MARKER' where id = 2;
commit;"
  for _ in $(seq 1 12); do
    OUT=$(topic "$1.APP.ORDERS" 1 2 3 900001)
    printf '%s' "$OUT" | grep -q 'id=2 op=u status=MARKER' && break
  done
  printf '%s\n' "$OUT" | sed 's/^/   Kafka: /'
  { printf '%s' "$OUT" | grep -q 'id=2 op=u status=MARKER'; } || die "the later marker update never arrived"
  [ "$(app_val "select count(*) from orders where id in (1, 3, 900001) and status = 'CHANGED';" | tr -d '[:space:]')" = "3" ] \
    || die "expected all three changes in Oracle"
  [ "$(task_state "$1")" = "RUNNING" ] || die "expected the connector to be RUNNING"
}

# ----------------------------------------------------------------------------------------------------------- OPENTX
cmd_opentx() {
  echo "== OPENTX: a transaction that is open when the snapshot starts, and commits after it (default settings) =="
  straddle opentx
  { printf '%s' "$OUT" | grep -qE 'id=1 op=u|id=900001'; } && die "did not expect the changes made before the snapshot SCN"
  { printf '%s' "$OUT" | grep -q 'id=1 op=r status=NEW'; } || die "expected row 1 with its OLD value in the snapshot"
  { printf '%s' "$OUT" | grep -q 'id=3 op=u status=CHANGED'; } || die "expected the change made after the snapshot SCN"
  ok "Oracle: 3 committed changes. Kafka: 1 of them. Row 1 keeps its old value, row 900001 doesn't exist. Task RUNNING"
  inlog 'No in-progress transactions will be captured' || die "expected the INFO line"
  ok "the only trace: INFO 'No in-progress transactions will be captured.'"
  drop_conn opentx
  straddle ignored "\"$BOUNDARY\":\"transaction_view_only\""
  { printf '%s' "$OUT" | grep -q 'id=900001'; } && die "the setting without the internal. prefix was expected to be ignored"
  ok "$BOUNDARY (no internal. prefix): ignored, same loss"
  drop_conn ignored
}

# --------------------------------------------------------------------------------------------------------- BOUNDARY
cmd_boundary() {
  echo "== BOUNDARY: the same, with internal.$BOUNDARY=transaction_view_only =="
  straddle boundary "\"internal.$BOUNDARY\":\"transaction_view_only\""
  { printf '%s' "$OUT" | grep -q 'id=1 op=u status=CHANGED' && printf '%s' "$OUT" | grep -q 'id=900001 op=c status=CHANGED' \
    && printf '%s' "$OUT" | grep -q 'id=3 op=u status=CHANGED'; } || die "expected all three changes"
  inlog 'was pending across snapshot boundary' || die "expected the 'pending across snapshot boundary' line"
  ok "all 3 changes arrived; log: 'was pending across snapshot boundary', 'Resetting start SCN'"
  drop_conn boundary
}

# -------------------------------------------------------------------------------------------------------------- DDL
cmd_ddl() {
  echo "== DDL: while ORDERS is being read and SHIPMENTS waits its turn (default snapshot.locking.mode=shared) =="
  local s e
  freeze ddl "APP.ORDERS,APP.SHIPMENTS"
  s=$(pdb_sql <<<"select 'MODES=' || listagg(o.object_name || ':' || l.locked_mode, ',') within group (order by o.object_name) from v\$locked_object l join dba_objects o on o.object_id = l.object_id where o.owner = 'APP';")
  [ "$(sig "$s" MODES)" = "ORDERS:2,SHIPMENTS:2" ] || die "expected ROW SHARE (2) locks on both tables: $s"
  ok "the connector holds ROW SHARE (mode 2) on both tables"
  for s in "alter table orders drop column pad" "truncate table orders" "alter table orders add (note varchar2(10))"; do
    e=$(ora "$(app_sql <<<"$s;")"); [ "$e" = "ORA-00054" ] || die "$s: expected ORA-00054, got '${e:-success}'"
    ok "$s -> ORA-00054"
  done
  e=$(app_sql <<<"create index orders_cust on orders (customer);"); [ -z "$(ora "$e")" ] || die "create index: $e"
  ok "create index on ORDERS -> works"
  e=$(app_sql <<<"create index ship_ord on shipments (order_id);"); [ -z "$(ora "$e")" ] || die "create index: $e"
  ok "create index on SHIPMENTS -> works"
  thaw; wait_events ddl.APP.SHIPMENTS 1000; wait_log 'Starting streaming'; [ "$(task_state ddl)" = "RUNNING" ] || die "expected RUNNING"
  ok "the snapshot completed: the indexes did no harm"
  drop_conn ddl

  freeze ddl2 "APP.ORDERS,APP.SHIPMENTS"
  e=$(app_sql <<<"alter table shipments add supplemental log data (primary key) columns;"); [ -z "$(ora "$e")" ] || die "add supplemental log: $e"
  thaw; wait_task ddl2 FAILED
  inlog 'ORA-01466' || die "expected ORA-01466 in the Connect log"
  e=$(offset_end ddl2.APP.ORDERS)
  ok "add supplemental log data on the waiting table -> works, then the snapshot FAILS: ORA-01466 ($e ORDERS rows already sent)"
  rest POST /connectors/ddl2/tasks/0/restart >/dev/null; wait_events ddl2.APP.SHIPMENTS 1000
  s=$(topic ddl2.APP.ORDERS); echo "   Kafka: $(printf '%s' "$s" | head -1)"
  { [ "$(sig "$s" DISTINCT)" = "$N" ] && [ "$(sig "$s" FIRST)" = "2" ] && [ "$(sig "$s" DUP)" -gt 0 ]; } || die "expected a second, complete snapshot"
  ok "a restart started the snapshot again from the first row: $(sig "$s" DUP) rows are in the topic twice"
  drop_conn ddl2
  app_sql >/dev/null <<<"alter table orders add constraint orders_chk check (id > 0);"
  freeze ddl3 "APP.ORDERS,APP.SHIPMENTS"
  e=$(app_sql <<<"alter table shipments add constraint ship_chk check (id > 0);"); [ -z "$(ora "$e")" ] || die "add constraint: $e"
  thaw; wait_task ddl3 FAILED; inlog 'ORA-01466' || die "expected ORA-01466"
  ok "add constraint on the waiting table -> the same ORA-01466"
  drop_conn ddl3
}

# ------------------------------------------------------------------------------------------------------------- UNDO
cmd_undo() {
  echo "== UNDO: 25 MB of undo, UNDO_RETENTION 10 seconds =="
  local m t
  m=$(run_sys < scripts/undo_small.sql 2>&1 || true)
  [ "$(sig "$m" UNDO | tr a-z A-Z)" = "UNDO_SMALL" ] || die "undo switch: $m"
  freeze quiet APP.ORDERS; sleep 60; thaw
  wait_events quiet.APP.ORDERS $N; wait_log 'Starting streaming'
  ok "60 s frozen, six times UNDO_RETENTION, nothing changed the table: the snapshot completed"
  drop_conn quiet
  freeze churn APP.ORDERS; t=$(date +%s)
  app_sql >/dev/null <<'SQL'
begin
  for i in 1 .. 60 loop
    update orders set pad = rpad(to_char(i), 200, 'y')
    where  id between 150001 + mod(i, 10) * 5000 and 155000 + mod(i, 10) * 5000;
    commit;
  end loop;
end;
/
SQL
  t=$(( $(date +%s) - t )); thaw; wait_task churn FAILED
  inlog 'ORA-01555' || die "expected ORA-01555"
  ok "$t s of updates to rows it hadn't read yet (300,000 row updates): FAILED with ORA-01555 after $(offset_end churn.APP.ORDERS) rows"
  drop_conn churn
}

# ------------------------------------------------------------------------------------------------------------ PURGE
cmd_purge() {
  echo "== PURGE: the archived logs are deleted while the snapshot is running =="
  local e s
  freeze purge APP.ORDERS
  app_sql >/dev/null <<<"update orders set status = 'DURING' where id = 5;
commit;"
  run_sys >/dev/null <<'SQL'
alter system switch logfile;
alter system switch logfile;
alter system switch logfile;
alter system checkpoint;
exec dbms_session.sleep(3)
exit
SQL
  docker exec -i "$C" rman target / >/dev/null <<<"delete noprompt archivelog all;"
  thaw; wait_task purge FAILED
  e=$(clog | grep -oE 'Online REDO LOG files or archive log files do not contain the offset scn [0-9]+\. Please perform a new snapshot' | head -1 || true)
  [ -n "$e" ] || die "expected 'do not contain the offset scn'"
  inlog 'Snapshot completed' || die "expected the snapshot itself to complete"
  ok "'Snapshot completed', then FAILED: $e"
  # Which of the two happens depends on whether Connect saved the "snapshot completed" offset before the task died.
  rest POST /connectors/purge/tasks/0/restart >/dev/null
  for _ in $(seq 1 30); do
    sleep 2; s=$(task_state purge)
    [ "$s" = FAILED ] && break
    [ "$(offset_end purge.APP.ORDERS)" -gt $((N + 1000)) ] && break
  done
  if [ "$s" = FAILED ]; then
    inlog 'no longer available on the server' || die "expected 'no longer available on the server'"
    ok "a restart refused: 'no longer available on the server'"
    s=$(rest GET /connectors/purge/config | python3 -c 'import json,sys; c=json.load(sys.stdin); c["snapshot.mode"]="when_needed"; print(json.dumps(c))')
    rest PUT /connectors/purge/config "$s" >/dev/null
    echo "   snapshot.mode=when_needed"
  fi
  wait_events purge.APP.ORDERS $((N + 190000))
  for _ in $(seq 1 20); do s=$(topic purge.APP.ORDERS 5); [ "$(sig "$s" FIRST)" = 2 ] && [ "$(sig "$s" DUP)" -gt 190000 ] && break; done
  printf '%s\n' "$s" | sed 's/^/   Kafka: /'
  { printf '%s' "$s" | grep -q 'id=5 op=r status=DURING'; } || die "expected row 5's new value only from the second snapshot"
  ok "the whole snapshot was taken again; row 5's change arrived only with it"
  drop_conn purge
}

# --------------------------------------------------------------------------------------------------------- EXTENDED
# sessions waiting for a SHARE (4) table lock, seen from the root
wait_req() { run_sys <<<"set heading off feedback off pages 0
select 'REQ=' || count(*) from v\$lock where type = 'TM' and request = 4;
exit" | grep -oE 'REQ=[0-9]+' | cut -d= -f2; }
cmd_extended() {
  echo "== EXTENDED: snapshot.locking.mode=extended =="
  local x='"snapshot.locking.mode":"extended"' t s
  tx_begin; tx "update orders set status = 'CHANGED' where id = 1;"; wait_tx 1
  register ext APP.ORDERS "$x"
  for _ in $(seq 1 200); do
    s=$(wait_req); [ "$s" != 0 ] && break; sleep 0.2
  done
  [ "$s" != 0 ] || die "expected the connector to wait for a SHARE lock, task $(task_state ext)"
  t=$(date +%s); app_sql >/dev/null <<<"update orders set status = 'W' where id = 77;
commit;"
  t=$(( $(date +%s) - t ))
  wait_task ext FAILED; inlog 'ORA-00054' || die "expected ORA-00054"
  [ "$t" -ge 4 ] || die "expected the other writer to queue, it waited $t s"
  ok "an idle open transaction on the table: FAILED with ORA-00054 after 10 s; an update of another row queued for $t s"
  tx "rollback;"; tx_end; drop_conn ext
  freeze ext2 APP.ORDERS "$x"
  ( a=$(date +%s); app_sql >/dev/null <<<"update orders set status = 'W2' where id = 78;
commit;"; echo $(( $(date +%s) - a )) >"$TMP/w" ) &
  sleep 12; [ ! -s "$TMP/w" ] || die "expected the writer to be blocked while the snapshot runs"
  thaw; wait; t=$(cat "$TMP/w"); wait_events ext2.APP.ORDERS $N
  ok "on a free table: the writer waited $t s, until the table had been read"
  drop_conn ext2
}

# ------------------------------------------------------------------------------------------------------ INCREMENTAL
cmd_incremental() {
  echo "== INCREMENTAL: snapshot.mode=no_data, then an incremental snapshot through the signal table =="
  local x='"snapshot.mode":"no_data","signal.data.collection":"FREEPDB1.APP.DEBEZIUM_SIGNAL"' n s t
  app_sql >/dev/null <<<"update orders set status = 'NEW' where id <= 100;
commit;"
  tx_begin; tx "update orders set status = 'CHANGED' where id = 1;"; wait_tx 1
  register inc APP.ORDERS "$x,\"incremental.snapshot.chunk.size\":\"20000\""
  wait_log 'Starting streaming'; t=$(date +%s); signal s1; wait_events inc.APP.ORDERS 60000
  rest POST /connectors/inc/tasks/0/restart >/dev/null
  wait_events inc.APP.ORDERS $N; t=$(( $(date +%s) - t ))
  tx "commit;"; wait_tx 0; tx_end
  app_sql >/dev/null <<<"update orders set status = 'MARKER' where id = 2;
commit;"
  for _ in $(seq 1 12); do s=$(topic inc.APP.ORDERS 1 2); printf '%s' "$s" | grep -q 'id=2 op=u status=MARKER' && break; done
  printf '%s\n' "$s" | sed 's/^/   Kafka: /'
  [ "$(sig "$s" DISTINCT)" = "$N" ] || die "expected every row"
  [ "$(sig "$s" DUP)" -le 40000 ] || die "expected the snapshot to resume, not to start again"
  ok "task restarted after 60,000 rows: it resumed; $(sig "$s" DUP) rows sent twice"
  { printf '%s' "$s" | grep -q 'id=1 op=u'; } && die "did not expect the open transaction's change"
  { printf '%s' "$s" | grep -q 'id=1 op=r status=NEW'; } || die "expected row 1's old value"
  ok "the transaction open at the start is still lost: row 1 keeps its old value"
  n=$(offset_end inc.APP.ORDERS); signal s2; wait_events inc.APP.ORDERS $((n + N - 10))
  s=$(topic inc.APP.ORDERS 1); printf '%s\n' "$s" | tail -2 | sed 's/^/   Kafka: /'
  { printf '%s' "$s" | grep -q 'id=1 op=r status=CHANGED'; } || die "expected the second incremental snapshot to repair row 1"
  ok "a second signal after that transaction ended: row 1 arrives with its new value"
  drop_conn inc
  register slow APP.ORDERS "$x"; wait_log 'Starting streaming'; signal s3; wait_events slow.APP.ORDERS 1
  n=$(offset_end slow.APP.ORDERS); t=$(date +%s); sleep 60; s=$(offset_end slow.APP.ORDERS); t=$(( $(date +%s) - t ))
  ok "default chunk size (1024): $(( (s - n) / t )) rows per second"
  drop_conn slow
}

cmd_all() {
  local d
  for d in opentx boundary ddl undo purge extended incremental; do cmd_setup; "cmd_$d"; echo; done
  echo ">> ALL DRILLS COMPLETE"
}

cmd_sql()     { docker exec -it "$C" sqlplus "/ as sysdba"; }
cmd_down()    { docker compose down; }
cmd_destroy() { docker compose down -v; }

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  opentx|boundary|ddl|undo|purge|extended|incremental) cmd_setup; "cmd_$1" ;;
  all) cmd_all ;;
  sql) cmd_sql ;;
  down) cmd_down ;;
  destroy) cmd_destroy ;;
  *) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
