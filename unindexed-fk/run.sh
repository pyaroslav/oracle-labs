#!/usr/bin/env bash
# Oracle unindexed-fk lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need Docker.
# Companion to the post on unindexed foreign keys on 23ai/26ai (no more enq: TM - contention, the DELETE still waits).
#
#   SETUP    : APP.CUSTOMERS (1,000 rows; 1-500 have orders, 501-1000 have none) and APP.ORDERS (200,000 rows) with
#              a foreign key ORDERS.CUSTOMER_ID -> CUSTOMERS and NO index on CUSTOMER_ID. Leftover APP sessions are
#              killed and every index on ORDERS except the primary key is dropped, so each drill starts clean.
#              The "blocker" changes one unrelated order and sits idle without committing for $HOLD s.
#   BLOCK    : a parent DELETE of a customer with no orders. Asserted: it waits until the blocker ends (event
#              "enq: TX - row lock contention", blocking_session = the blocker, never "enq: TM - contention");
#              a child INSERT started while it waits doesn't queue behind it; a child transaction that starts
#              after the DELETE doesn't hold it up; an UPDATE of the parent key waits too; an UPDATE of a non-key
#              parent column doesn't wait at all.
#   TIMEOUT  : DDL_LOCK_TIMEOUT = 3 in the deleting session. Asserted: it changes nothing, the DELETE still waits.
#   DEADLOCK : two sessions each insert an order, then each deletes a different customer. Asserted: ORA-00060, and
#              the deadlock graph shows TX resources, not TM.
#   COST     : deleting 100 customers that have no orders. Asserted: without the index each deleted row reads the
#              whole child table (session logical reads); with it, a few reads per row.
#   INDEX    : CREATE INDEX on ORDERS(CUSTOMER_ID). Asserted: the BLOCK case no longer waits; an uncommitted order for
#              the SAME customer still makes the DELETE wait (that one is the real constraint check).
#   ORDER    : composite indexes. Asserted: (AMOUNT, CUSTOMER_ID) doesn't help, the DELETE still waits;
#              (CUSTOMER_ID, AMOUNT) does. The FK columns have to lead the index.
#   LEGACY   : the same BLOCK and DEADLOCK cases on Oracle Database 21c XE (separate, throwaway container). Asserted:
#              enq: TM - contention, a new child INSERT queues behind the waiting DELETE, and TM in the deadlock graph.
#   FIND     : the query in the post. Asserted: it lists ORDERS.CUSTOMER_ID without an index and with the
#              (AMOUNT, CUSTOMER_ID) index, and nothing with (CUSTOMER_ID, AMOUNT).
#
#   ./run.sh up        # start the database (first run pulls the image)
#   ./run.sh setup     # create the schema (safe to rerun)
#   ./run.sh block | timeout | deadlock | cost | index | order | find
#   ./run.sh all       # every drill, each from setup
#   ./run.sh legacy    # BLOCK + DEADLOCK on 21c XE in a throwaway container, for the before/after
#   ./run.sh sql       # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-unindexed-fk-lab
PDB=FREEPDB1
TRACE=/opt/oracle/diag/rdbms/free/FREE/trace
LEGACY=0   # 1 while the legacy drill runs against the 21c container
if [ "${1:-}" = legacy ]; then C=ora-unindexed-fk-21c; PDB=XEPDB1; TRACE=/opt/oracle/diag/rdbms/xe/XE/trace; LEGACY=1; fi
export LAB_PORT="${LAB_PORT:-1521}"
APP="app/App_Passw0rd1@localhost:1521/$PDB"
HOLD=15   # how long the blocker keeps its transaction open

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok() { echo "   OK: $*"; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
pdb_val() { printf 'set pages 0 feedback off heading off lines 300\nalter session set container = %s;\n%s\nexit\n' "$PDB" "$1" | run_sys \
  | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | grep -v '^Session altered' | head -1 || true; }
app_sql() { docker exec -i "$C" sqlplus -s -L "$APP" 2>&1 || true; }
app_val() { printf 'set pages 0 feedback off heading off lines 300\n%s\nexit\n' "$1" | app_sql | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | head -1 || true; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for i in $(seq 1 90); do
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
  for i in $(seq 1 "${3:-120}"); do docker exec "$C" grep -q "$2" "/tmp/$1.out" 2>/dev/null && return 0; sleep 1; done
  out "$1" | tail -20; die "session $1 never printed $2"
}
ms() { wait_for "$1" ELAPSED_MS "${2:-120}"; out "$1" | grep -oE 'ELAPSED_MS=[0-9]+' | cut -d= -f2; }
secs() { echo $(( ($1 + 500) / 1000 )); }

# blocker <name> <statement> [hold]: run the statement, print its SID, sit idle without committing, then roll back
blocker() {
  printf "set feedback on heading off pages 0\nselect 'SID='||sys_context('userenv','sid') from dual;\n%s;\nhost sleep %s\nrollback;\nexit\n" \
    "$2" "${3:-$HOLD}" | bg "$1"
  wait_for "$1" 'SID=' 60; sleep 1
}
sid_of() { out "$1" | grep -m1 -oE 'SID=[0-9]+' | cut -d= -f2; }
# parent <name> <statement>: the session that changes the parent table
parent() {
  printf "set feedback on heading off pages 0\nselect 'SID='||sys_context('userenv','sid') from dual;\n%s;\nrollback;\nexit\n" "$2" | bg "$1"
  wait_for "$1" 'SID=' 60
}
DEL="delete from customers where id = 998"
UNRELATED="update orders set amount = amount + 1 where id = 7"
# events <sid>: the wait event and blocking session of a session, sampled for a few seconds
events() {
  for i in 1 2 3; do
    pdb_val "select event||'|'||blocking_session from v\$session where sid = $1;"
    sleep 1
  done | sort -u
}

cmd_up() { docker compose up -d; wait_healthy; }

cmd_setup() {
  wait_healthy
  pdb_val "begin for s in (select sid, serial# from v\$session where username = 'APP') loop
    execute immediate 'alter system kill session ''' || s.sid || ',' || s.serial# || ''' immediate'; end loop; end;
/" >/dev/null
  for i in $(seq 1 30); do [ "$(pdb_val "select count(*) from v\$session where username = 'APP';")" = 0 ] && break; sleep 1; done
  printf 'alter session set container = %s;\ngrant select on v_$mystat to app;\ngrant select on v_$statname to app;\nexit\n' "$PDB" | run_sys >/dev/null
  app_sql >/dev/null <<'EOF'
whenever sqlerror continue
drop table orders purge;
drop table customers purge;
whenever sqlerror exit failure
create table customers (id number primary key, name varchar2(30));
insert into customers select level, 'C' || level from dual connect by level <= 1000;
create table orders (
  id          number primary key,
  customer_id number not null constraint orders_customer_fk references customers,
  amount      number);
insert into orders select level, mod(level - 1, 500) + 1, level from dual connect by level <= 200000;
commit;
create or replace function lr return number as n number;
begin
  select m.value into n from v$mystat m join v$statname s on s.statistic# = m.statistic#
   where s.name = 'session logical reads';
  return n;
end;
/
exec dbms_stats.gather_schema_stats('APP')
EOF
  [ "$(app_val "select count(*) from orders;")" = 200000 ] || die "setup did not create APP.ORDERS"
  [ "$(app_val "select count(*) from user_indexes where table_name = 'ORDERS';")" = 1 ] || die "ORDERS should only have its PK index"
}

cmd_block() {
  echo "== BLOCK: a parent DELETE vs one unrelated, uncommitted change on the child (no index on ORDERS.CUSTOMER_ID)"
  blocker b "$UNRELATED"
  parent a "$DEL"; sleep 2
  local ev; ev=$(events "$(sid_of a)")
  echo "$ev" | sed 's/^/   waiting: /'
  echo "$ev" | grep -q "enq: TX - row lock contention|$(sid_of b)" || die "expected enq: TX - row lock contention, blocked by the blocker"
  echo "$ev" | grep -q 'enq: TM' && die "did not expect enq: TM - contention on this release"
  ok "the DELETE waits on enq: TX - row lock contention, blocking_session = the blocker; no TM wait"
  # a new child INSERT while the DELETE waits, and a child transaction that starts after the DELETE
  printf "set feedback on\ninsert into orders values (900001, 9, 1);\nrollback;\nexit\n" | bg c
  blocker late "update orders set amount = amount + 1 where id = 9" $((HOLD + 20))
  local c a; c=$(ms c); a=$(ms a 90)
  echo "   new child INSERT while the DELETE waited: ${c} ms; the DELETE took $(secs "$a") s (blocker held ${HOLD} s)"
  [ "$c" -lt 2000 ] || die "the child INSERT queued behind the waiting DELETE"
  ok "new DML on the child doesn't queue behind the waiting DELETE"
  [ "$a" -ge $(( (HOLD - 3) * 1000 )) ] || die "the DELETE did not wait for the blocker"
  [ "$a" -lt $(( (HOLD + 5) * 1000 )) ] || die "the DELETE also waited for a transaction that started after it"
  ok "the DELETE waited for the transaction that was open when it started, not for the one that started later"
  ms b 60 >/dev/null; ms late 90 >/dev/null
  blocker b "$UNRELATED" 8
  parent a "update customers set name = 'renamed' where id = 998"
  a=$(ms a 30); echo "   UPDATE of a non-key parent column: ${a} ms"
  [ "$a" -lt 2000 ] || die "a non-key parent UPDATE should not wait"
  ok "an UPDATE that doesn't touch the parent key doesn't wait"
  ms b 30 >/dev/null
  blocker b "$UNRELATED" 8
  parent a "update customers set id = 1998 where id = 998"
  a=$(ms a 30); echo "   UPDATE of the parent key: $(secs "$a") s"
  [ "$a" -ge 4000 ] || die "an UPDATE of the parent key should wait like the DELETE"
  ok "an UPDATE of the parent key waits like the DELETE"
  ms b 30 >/dev/null
}

cmd_timeout() {
  echo "== TIMEOUT: DDL_LOCK_TIMEOUT = 3 in the deleting session"
  blocker b "$UNRELATED"
  parent a "alter session set ddl_lock_timeout = 3;
$DEL"
  local a; a=$(ms a 60); echo "   the DELETE took $(secs "$a") s"
  [ "$a" -ge $(( (HOLD - 3) * 1000 )) ] || die "DDL_LOCK_TIMEOUT cut the wait short"
  out a | grep -q 'ORA-' && die "did not expect an error"
  ok "DDL_LOCK_TIMEOUT doesn't apply: the DELETE waits for the blocker, no ORA-00054"
  ms b 30 >/dev/null
}

cmd_deadlock() {
  echo "== DEADLOCK: each session inserts an order, then deletes a different customer"
  docker exec "$C" bash -c "rm -f /tmp/dl_before; ls $TRACE/*.trc > /tmp/dl_before 2>/dev/null || true"
  printf "insert into orders values (900011, 7, 1);\nhost sleep 3\ndelete from customers where id = 997;\nhost sleep 3\nrollback;\nexit\n" | bg a
  printf "insert into orders values (900012, 8, 1);\nhost sleep 4\ndelete from customers where id = 996;\nhost sleep 3\nrollback;\nexit\n" | bg b
  ms a 60 >/dev/null; ms b 60 >/dev/null
  local e; e=$( (out a; out b) | grep -m1 -oE 'ORA-00060[^.]*' || true)
  [ -n "$e" ] || die "expected ORA-00060"
  echo "   $e"
  local g; g=$(docker exec "$C" bash -c "for f in \$(grep -l 'DEADLOCK DETECTED' $TRACE/*.trc); do grep -qx \"\$f\" /tmp/dl_before || { grep -A4 'Deadlock graph' \"\$f\" | tail -2; break; }; done")
  echo "$g" | sed 's/^/   graph: /'
  if [ "$LEGACY" = 1 ]; then
    echo "$g" | grep -q '^TM-' || die "expected TM resources in the deadlock graph on 21c"
    ok "ORA-00060; on 21c the graph shows TM resources (SX held, SSX wanted): the textbook fingerprint"
  else
    echo "$g" | grep -q '^TX-' || die "expected TX resources in the deadlock graph"
    echo "$g" | grep -q '^TM-' && die "did not expect TM resources in the deadlock graph"
    ok "ORA-00060; the graph shows TX resources held X / waited S, not TM"
  fi
}

cmd_cost() {
  echo "== COST: delete 100 customers that have no orders"
  local u i
  u=$(printf 'var a number\nexec :a := lr\ndelete from customers where id between 801 and 900;\nset pages 0 feedback off heading off\nselect lr - :a from dual;\nrollback;\nexit\n' | app_sql | grep -E '^\s*[0-9]+\s*$' | tr -d ' ')
  app_sql >/dev/null <<<"create index orders_cust_ix on orders (customer_id);"
  i=$(printf 'var a number\nexec :a := lr\ndelete from customers where id between 801 and 900;\nset pages 0 feedback off heading off\nselect lr - :a from dual;\nrollback;\nexit\n' | app_sql | grep -E '^\s*[0-9]+\s*$' | tr -d ' ')
  app_sql >/dev/null <<<"drop index orders_cust_ix;"
  local blocks; blocks=$(app_val "select blocks from user_tables where table_name = 'ORDERS';")
  echo "   logical reads: ${u} without the index, ${i} with it (ORDERS has ${blocks} blocks)"
  [ "$u" -gt $(( 100 * blocks / 2 )) ] || die "expected about one full scan of ORDERS per deleted row"
  [ "$u" -gt $(( 20 * i )) ] || die "expected the index to cut the reads by far more than 20x"
  ok "without the index every deleted parent row reads the whole child table"
}

cmd_index() {
  echo "== INDEX: CREATE INDEX on ORDERS (CUSTOMER_ID)"
  app_sql >/dev/null <<<"create index orders_cust_ix on orders (customer_id);"
  blocker b "$UNRELATED" 8
  parent a "$DEL"
  local a; a=$(ms a 30); echo "   the DELETE with an unrelated open change on the child: ${a} ms"
  [ "$a" -lt 2000 ] || die "with the index the DELETE should not wait"
  ok "with the index, an unrelated open change on the child no longer holds up the DELETE"
  ms b 30 >/dev/null
  blocker b "insert into orders values (900021, 998, 1)"
  parent a "$DEL"
  a=$(ms a 60); echo "   the DELETE with an uncommitted order for the SAME customer: $(secs "$a") s"
  [ "$a" -ge $(( (HOLD - 3) * 1000 )) ] || die "an order for the same customer must still make the DELETE wait"
  ok "an uncommitted order for the same customer still makes it wait (that's the real check, index or not)"
  ms b 30 >/dev/null
}

cmd_order() {
  echo "== ORDER: which composite index counts"
  local a
  app_sql >/dev/null <<<"create index orders_amt_cust_ix on orders (amount, customer_id);"
  blocker b "$UNRELATED" 8; parent a "$DEL"; a=$(ms a 30)
  echo "   index (AMOUNT, CUSTOMER_ID): the DELETE took $(secs "$a") s"
  [ "$a" -ge 4000 ] || die "an index that doesn't start with the FK column should not help"
  ok "an index with CUSTOMER_ID second doesn't count"
  ms b 30 >/dev/null
  app_sql >/dev/null <<<"drop index orders_amt_cust_ix;
create index orders_cust_amt_ix on orders (customer_id, amount);"
  blocker b "$UNRELATED" 8; parent a "$DEL"; a=$(ms a 30)
  echo "   index (CUSTOMER_ID, AMOUNT): the DELETE took ${a} ms"
  [ "$a" -lt 2000 ] || die "an index that starts with the FK column should help"
  ok "an index that starts with CUSTOMER_ID counts"
  ms b 30 >/dev/null
  app_sql >/dev/null <<<"drop index orders_cust_amt_ix;"
}

FIND_SQL="select c.table_name || '.' || c.constraint_name || ' (' ||
       listagg(cc.column_name, ', ') within group (order by cc.position) || ')'
  from user_constraints c
  join user_cons_columns cc on cc.constraint_name = c.constraint_name
 where c.constraint_type = 'R'
   and not exists (
         select 1
           from user_ind_columns ic
          where ic.table_name = c.table_name
            and ic.column_position <= (select count(*) from user_cons_columns x where x.constraint_name = c.constraint_name)
            and ic.column_name in (select column_name from user_cons_columns x where x.constraint_name = c.constraint_name)
          group by ic.index_name
         having count(*) = (select count(*) from user_cons_columns x where x.constraint_name = c.constraint_name))
 group by c.table_name, c.constraint_name;"

cmd_find() {
  echo "== FIND: foreign keys with no index that starts with their columns"
  local r
  r=$(app_val "$FIND_SQL"); echo "   no index:               ${r:-<none>}"
  [ "$r" = "ORDERS.ORDERS_CUSTOMER_FK (CUSTOMER_ID)" ] || die "the query should list ORDERS_CUSTOMER_FK"
  app_sql >/dev/null <<<"create index orders_amt_cust_ix on orders (amount, customer_id);"
  r=$(app_val "$FIND_SQL"); echo "   (AMOUNT, CUSTOMER_ID):  ${r:-<none>}"
  [ "$r" = "ORDERS.ORDERS_CUSTOMER_FK (CUSTOMER_ID)" ] || die "a non-leading index must not count"
  app_sql >/dev/null <<<"drop index orders_amt_cust_ix;
create index orders_cust_amt_ix on orders (customer_id, amount);"
  r=$(app_val "$FIND_SQL"); echo "   (CUSTOMER_ID, AMOUNT):  ${r:-<none>}"
  [ -z "$r" ] || die "a leading index should clear the finding"
  app_sql >/dev/null <<<"drop index orders_cust_amt_ix;"
  ok "the query finds the unindexed FK, and only a leading index clears it"
}

cmd_legacy() {
  echo "== LEGACY: the same BLOCK case on Oracle Database 21c XE (gvenzl/oracle-xe:21-slim, about 2 GB on first pull)"
  docker rm -f "$C" >/dev/null 2>&1 || true
  docker run -d --name "$C" -e ORACLE_PASSWORD=Lab_Passw0rd1 -e APP_USER=app -e APP_USER_PASSWORD=App_Passw0rd1 \
    gvenzl/oracle-xe:21-slim >/dev/null
  trap 'docker rm -f "$C" >/dev/null 2>&1 || true' EXIT
  cmd_setup
  echo "   release: $(pdb_val "select version_full from v\$instance;")"
  blocker b "$UNRELATED"
  parent a "$DEL"; sleep 2
  local ev; ev=$(events "$(sid_of a)")
  echo "$ev" | sed 's/^/   waiting: /'
  echo "$ev" | grep -q "enq: TM - contention|$(sid_of b)" || die "expected enq: TM - contention on 21c"
  ok "on 21c the DELETE waits on enq: TM - contention"
  printf "set feedback on\ninsert into orders values (900001, 9, 1);\nrollback;\nexit\n" | bg c
  local c a; c=$(ms c 60); a=$(ms a 60)
  echo "   new child INSERT while the DELETE waited: $(secs "$c") s; the DELETE took $(secs "$a") s"
  [ "$c" -ge 4000 ] || die "on 21c the child INSERT should queue behind the waiting DELETE"
  ok "on 21c new DML on the child queues behind the waiting DELETE: the whole child table stalls"
  ms b 30 >/dev/null
  cmd_setup; cmd_deadlock
  echo; echo "LEGACY DRILL PASSED (21c); the container is removed on exit"
}

cmd_all() {
  for d in block timeout deadlock cost index order find; do cmd_setup; "cmd_$d"; done
  echo; echo "ALL DRILLS PASSED ($(pdb_val "select version_full from v\$instance;"))"
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  block|timeout|deadlock|cost|index|order|find) cmd_setup; "cmd_$1" ;;
  legacy) cmd_legacy ;;
  all) cmd_all ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,30p' "$0"; exit 1 ;;
esac
