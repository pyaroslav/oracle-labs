#!/usr/bin/env bash
# Oracle JSON duality lab — driver. JSON-relational duality views on Oracle AI Database 26ai Free, written to through
# SQL the way two applications would. Everything runs via `docker exec`, so you only need Docker.
# Companion to the post on 26ai JSON duality views.
#
#   SETUP    : APP.ORDERS and APP.ORDER_LINES; ORDERS.INTERNAL_NOTE is a column the view doesn't map. ORDERS_DV maps
#              an order and its lines (lines: @insert @update @delete); ORDERS_NODEL_DV is the same without @delete
#              on lines. One document, order 1, with lines 11 (qty 10), 12 (qty 20) and 13 (qty 30). Every drill
#              starts from this state.
#   ETAG     : app A keeps a copy of the document; app B sets line 11's qty to 99 through the view and commits.
#              Asserted: A writing its copy back WITH its ETAG fails with ORA-42699 and changes nothing; a write
#              done in the database (JSON_TRANSFORM on the current document) keeps B's 99; A writing its copy back
#              WITHOUT _metadata succeeds and sets qty back to 10, with no error: B's change is gone.
#   OMIT     : app A sends back its copy (current ETAG). Asserted: without line 13 in the lines array that row is deleted,
#              valid ETAG; a document with no lines field deletes all three; the same through ORDERS_NODEL_DV fails
#              with ORA-40938; a field the view doesn't define fails with ORA-40944; INTERNAL_NOTE, which the view
#              doesn't map, survives a full replace.
#   CONFLICT : a batch session updates line 13 in the base table and stays open $HOLD s. Asserted: a write through
#              the view to the same document fails at once (no wait) with ORA-40896, or ORA-42698 when it changes
#              the lines; so does app A's full document with the current etag. An open change to the unmapped
#              INTERNAL_NOTE doesn't block a view write of line 13, and fails a view write of the status (the same
#              ORDERS row) at once with ORA-42698. The other way round, with a write through the view left open: a
#              base-table update of another line doesn't wait, an update of the same line waits for it, and when the
#              base-table change commits first, the view's commit still works.
#   HASH     : asserted: the ETAG is a hash of the document's content: a change to INTERNAL_NOTE leaves it as it
#              was, a change to a line's qty changes it, and setting the qty back restores the original ETAG; a full
#              replace that changes only the status writes one undo record, the same as a plain UPDATE of that row.
#
#   ./run.sh up         # start the container (first run pulls the image)
#   ./run.sh etag | omit | conflict | hash
#   ./run.sh all        # every drill, about a minute
#   ./run.sh sql        # SQL*Plus as APP
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-json-duality-lab
export LAB_PORT="${LAB_PORT:-1521}"
APP="app/App_Passw0rd1@localhost:1521/FREEPDB1"
HOLD=12

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
app_sql() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$APP" 2>&1 || true; }
app_val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | app_sql | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | head -1; }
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

reset() {
  local m
  docker exec -i "$C" sqlplus -s -L "sys/Lab_Passw0rd1@localhost:1521/FREEPDB1 as sysdba" < scripts/grants.sql >/dev/null 2>&1 || true
  m=$(app_sql < scripts/app.sql)
  [ "$(sig "$m" DOCS)" = 1 ] && [ "$(sig "$m" LINES)" = 3 ] || die "setup: expected 1 document with 3 lines: $m"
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
# holder <name> <statement> [seconds] [commit|rollback]: run it, say READY, stay idle with the transaction open, end it
holder() {
  printf "set feedback on\n%s;\nprompt READY\nhost sleep %s\n%s;\nprompt ENDED\nexit\n" "$1" "${3:-$HOLD}" "${4:-rollback}" | bg "$2"
  wait_for "$2" READY 60
}
# timed <statement> [commit|rollback]: run it in a new APP session; prints the output, ELAPSED_MS on the last line
timed() { printf "set feedback on\n%s;\n%s;\nexit\n" "$1" "${2:-rollback}" | bg t; ms t 120 >/dev/null; out t; }

# the writes the apps do (single-quoted: $ is a JSON path here, not a shell variable)
B_QTY99='update orders_dv d set d.data = json_transform(d.data, set '\''$.lines[0].qty'\'' = 99) where d.data."_id" = 1'
DV_STATUS='update orders_dv d set d.data = json_transform(d.data, set '\''$.status'\'' = '\''shipped'\'') where d.data."_id" = 1'
DV_LINE13='update orders_dv d set d.data = json_transform(d.data, set '\''$.lines[2].qty'\'' = 31) where d.data."_id" = 1'
DV_LINE11='update orders_dv d set d.data = json_transform(d.data, set '\''$.lines[0].qty'\'' = 11) where d.data."_id" = 1'
BASE_LINE13='update order_lines set qty = 29 where line_id = 13'
BASE_LINE11='update order_lines set qty = 9 where line_id = 11'
BASE_NOTE="update orders set internal_note = 'batch' where order_id = 1"
qty() { app_val "select qty from order_lines where line_id = $1;"; }
etag() { app_val "select json_value(data, '\$._metadata.etag') from orders_dv;"; }

cmd_etag() {
  echo "== ETAG: app A keeps a copy of the order; app B changes line 11 through the view"
  local m
  app_sql >/dev/null <<'SQL'
create table app_copy as select json_serialize(data) doc from orders_dv;
SQL
  echo "   app A: copy of order 1 taken (line 11 qty $(qty 11), etag $(etag))"
  printf '%s;\ncommit;\n' "$B_QTY99" | app_sql >/dev/null
  [ "$(qty 11)" = 99 ] || die "B's update should have set qty 99"
  echo "   app B: line 11 qty -> 99, committed (etag now $(etag))"
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_dv d set d.data = (select json_transform(doc, set '$.status' = 'shipped') from app_copy)
 where d.data."_id" = 1;
rollback;
SQL
)
  [ "$(ora "$m")" = ORA-42699 ] || die "A's copy WITH its etag should fail with ORA-42699: $m"
  [ "$(qty 11)" = 99 ] || die "the failed write should change nothing"
  ok "A writes its copy back WITH the etag: ORA-42699 (etag mismatch); line 11 stays 99"
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_dv d set d.data = json_transform(d.data, set '$.status' = 'shipped') where d.data."_id" = 1;
select 'QTY=' || qty from order_lines where line_id = 11;
rollback;
SQL
)
  [ "$(sig "$m" QTY)" = 99 ] || die "a JSON_TRANSFORM on the current document should keep B's 99: $m"
  ok "control: the same change done in the database (JSON_TRANSFORM on the current document) keeps B's 99"
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_dv d set d.data = (select json_transform(doc, set '$.status' = 'shipped', remove '$._metadata') from app_copy)
 where d.data."_id" = 1;
commit;
SQL
)
  printf '%s\n' "$m" | grep -q '1 row updated' || die "A's copy WITHOUT _metadata should be accepted: $m"
  [ -z "$(ora "$m")" ] || die "expected no error: $m"
  [ "$(qty 11)" = 10 ] || die "expected B's 99 to be overwritten with A's 10, got $(qty 11)"
  [ "$(app_val "select status from orders where order_id = 1;")" = shipped ] || die "A's status should be stored"
  ok "A writes its copy back WITHOUT _metadata: 1 row updated, no error; line 11 is back to 10, B's 99 is gone"
}

cmd_omit() {
  echo "== OMIT: app A sends back the document it holds, with parts left out (its copy has the current etag)"
  local m
  app_sql >/dev/null <<'SQL'
create table app_copy as select json_serialize(data) doc from orders_dv;
SQL
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_dv d set d.data = (select json_transform(doc, remove '$.lines[2]') from app_copy) where d.data."_id" = 1;
select 'LINES=' || count(*) from order_lines;
select 'GONE=' || count(*) from order_lines where line_id = 13;
rollback;
SQL
)
  [ -z "$(ora "$m")" ] || die "the replace with a valid etag should work: $m"
  [ "$(sig "$m" LINES)" = 2 ] && [ "$(sig "$m" GONE)" = 0 ] || die "line 13 should be deleted: $m"
  ok "a document without line 13 (etag valid): ORDER_LINES row 13 deleted, 2 lines left"
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_dv d set d.data = (select json_transform(doc, remove '$.lines') from app_copy) where d.data."_id" = 1;
select 'LINES=' || count(*) from order_lines;
rollback;
SQL
)
  [ "$(sig "$m" LINES)" = 0 ] || die "a document without the lines field should delete all lines: $m"
  ok "a document with no lines field: all 3 ORDER_LINES rows deleted"
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_nodel_dv d set d.data = json_transform(d.data, remove '$.lines[2]') where d.data."_id" = 1;
rollback;
SQL
)
  [ "$(ora "$m")" = ORA-40938 ] || die "without @delete the replace should fail with ORA-40938: $m"
  [ "$(app_val "select count(*) from order_lines;")" = 3 ] || die "all lines should remain"
  ok "through ORDERS_NODEL_DV (no @delete on lines): ORA-40938, all 3 lines remain"
  m=$(app_val "select listagg(view_name || ':' || allow_delete, ',') within group (order by view_name) from user_json_duality_view_tabs where table_name = 'ORDER_LINES';")
  [ "$m" = "ORDERS_DV:TRUE,ORDERS_NODEL_DV:FALSE" ] || die "USER_JSON_DUALITY_VIEW_TABS.ALLOW_DELETE for ORDER_LINES: $m"
  ok "USER_JSON_DUALITY_VIEW_TABS shows it: ORDER_LINES ALLOW_DELETE is TRUE in ORDERS_DV, FALSE in ORDERS_NODEL_DV"
  m=$(app_sql <<'SQL'
set feedback on heading off
update orders_dv d set d.data = (select json_transform(doc, set '$.priority' = 'high') from app_copy) where d.data."_id" = 1;
rollback;
SQL
)
  [ "$(ora "$m")" = ORA-40944 ] || die "a field the view doesn't define should fail with ORA-40944: $m"
  ok "a document with a field the view doesn't define (priority): ORA-40944, 'The input JSON document is invalid'"
  app_sql >/dev/null <<'SQL'
update orders set internal_note = 'keep me' where order_id = 1;
commit;
update orders_dv d set d.data = (select json_transform(data, set '$.status' = 'shipped', remove '$._metadata')
                                   from orders_dv where json_value(data, '$._id') = 1)
 where d.data."_id" = 1;
commit;
SQL
  [ "$(app_val "select internal_note || '/' || status from orders where order_id = 1;")" = "keep me/shipped" ] \
    || die "INTERNAL_NOTE should survive a full replace"
  ok "control: INTERNAL_NOTE, which the view doesn't map, survives a full replace"
}

cmd_conflict() {
  echo "== CONFLICT: a batch job's open transaction, and writes through the view"
  local m t
  app_sql >/dev/null <<'SQL'
create table app_copy as select json_serialize(data) doc from orders_dv;
SQL
  holder "$BASE_LINE13" batch
  echo "   batch: UPDATE order_lines (line 13) in the base table, transaction open for ${HOLD} s"
  m=$(timed "$DV_STATUS"); t=$(sig "$m" ELAPSED_MS)
  [ "$(ora "$m")" = ORA-40896 ] || die "the view write of the status should fail with ORA-40896: $m"
  [ "$t" -lt 3000 ] || die "expected it to fail at once, took $t ms"
  ok "view write of the order's status: ORA-40896 'Concurrent modification detected to document' after $t ms (no wait)"
  m=$(timed "$DV_LINE13"); t=$(sig "$m" ELAPSED_MS)
  [ "$(ora "$m")" = ORA-42698 ] || die "the view write of line 13 should fail with ORA-42698: $m"
  [ "$t" -lt 3000 ] || die "expected it to fail at once, took $t ms"
  ok "view write of line 13: ORA-42698 'Concurrent modification detected to field lines' after $t ms"
  m=$(timed "update orders_dv d set d.data = (select json_transform(doc, set '\$.status' = 'shipped') from app_copy) where d.data.\"_id\" = 1"); t=$(sig "$m" ELAPSED_MS)
  [ "$(ora "$m")" = ORA-40896 ] && [ "$t" -lt 3000 ] || die "the app's full document should fail at once with ORA-40896: $m"
  ok "the app's full document (current etag) sent back: ORA-40896 after $t ms"
  wait_for batch ENDED 60
  holder "$BASE_NOTE" batch
  m=$(timed "$DV_LINE13"); t=$(sig "$m" ELAPSED_MS)
  [ -z "$(ora "$m")" ] && [ "$t" -lt 3000 ] || die "an open change to INTERNAL_NOTE shouldn't block: $m"
  ok "control: batch updates only INTERNAL_NOTE (not in the view): a view write of line 13 works, $t ms"
  m=$(timed "$DV_STATUS"); t=$(sig "$m" ELAPSED_MS)
  [ "$(ora "$m")" = ORA-42698 ] && [ "$t" -lt 3000 ] || die "a view write of the same ORDERS row should fail at once with ORA-42698: $m"
  printf '%s\n' "$m" | tr '\n' ' ' | grep -q "table 'ORDERS'" || die "expected ORA-42698 to name table ORDERS: $m"
  ok "...but a view write of the status (same ORDERS row): ORA-42698 'to table ORDERS' after $t ms, no wait"
  wait_for batch ENDED 60
  holder "$DV_LINE11" app
  echo "   app: write through the view (line 11), transaction open for ${HOLD} s"
  m=$(timed "$BASE_LINE13"); t=$(sig "$m" ELAPSED_MS)
  [ -z "$(ora "$m")" ] && [ "$t" -lt 3000 ] || die "a base update of another line shouldn't wait: $m"
  ok "base-table update of line 13: no wait ($t ms)"
  m=$(timed "$BASE_LINE11"); t=$(sig "$m" ELAPSED_MS)
  [ -z "$(ora "$m")" ] && [ "$t" -gt 5000 ] || die "a base update of line 11 should wait for the view write: $m"
  ok "base-table update of line 11, the row the view write changed: waited $t ms, until the app rolled back"
  wait_for app ENDED 60
  holder "$DV_LINE11" app 6 commit
  printf '%s;\ncommit;\n' "$BASE_LINE13" | app_sql >/dev/null
  wait_for app ENDED 60
  m=$(out app)
  printf '%s\n' "$m" | grep -q 'Commit complete' || die "the view's commit should work: $m"
  [ -z "$(ora "$m")" ] || die "expected no error at the view's commit: $m"
  [ "$(qty 11)/$(qty 13)" = "11/29" ] || die "both changes should be stored, got $(qty 11)/$(qty 13)"
  ok "base-table change to line 13 committed while the view write was open: the view's COMMIT works, both stored"
}

cmd_hash() {
  echo "== HASH: what changes the ETAG, and what a full replace writes"
  local e0 e1 e2 e3 m
  e0=$(etag)
  printf "%s;\ncommit;\n" "$BASE_NOTE" | app_sql >/dev/null; e1=$(etag)
  [ "$e1" = "$e0" ] || die "a change to INTERNAL_NOTE should leave the etag alone"
  ok "INTERNAL_NOTE changed: etag unchanged ($e1)"
  printf "update order_lines set qty = 12 where line_id = 11;\ncommit;\n" | app_sql >/dev/null; e2=$(etag)
  [ "$e2" != "$e0" ] || die "a qty change should change the etag"
  printf "update order_lines set qty = 10 where line_id = 11;\ncommit;\n" | app_sql >/dev/null; e3=$(etag)
  [ "$e3" = "$e0" ] || die "setting qty back should restore the original etag ($e0), got $e3"
  ok "line 11 qty 10 -> 12: etag $e2; back to 10: etag $e3 again (a hash of the content)"
  m=$(app_sql <<'SQL'
set heading off feedback off
update orders_dv d set d.data = (select json_transform(data, set '$.status' = 'paid') from orders_dv
                                  where json_value(data, '$._id') = 1)
 where d.data."_id" = 1;
select 'DV=' || used_urec from v$transaction
 where addr = (select taddr from v$session where sid = sys_context('userenv', 'sid'));
rollback;
update orders set status = 'paid' where order_id = 1;
select 'PLAIN=' || used_urec from v$transaction
 where addr = (select taddr from v$session where sid = sys_context('userenv', 'sid'));
rollback;
SQL
)
  [ "$(sig "$m" DV)" = 1 ] && [ "$(sig "$m" PLAIN)" = 1 ] || die "expected 1 undo record each: $m"
  ok "a full replace of the document that changes only the status: 1 undo record (a plain UPDATE: 1)"
}

cmd_all() {
  local d
  for d in etag omit conflict hash; do reset; "cmd_$d"; done
  echo; echo ">> ALL DRILLS PASSED ($(printf 'set heading off pages 0\nselect version_full from v$instance;\nexit\n' | run_sys | tr -d ' \r\n'))"
}

case "${1:-}" in
  up) docker compose up -d; wait_healthy ;;
  etag|omit|conflict|hash) wait_healthy; reset; "cmd_$1" ;;
  all) wait_healthy; cmd_all ;;
  sql) docker exec -it "$C" sqlplus -L "$APP" ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,33p' "$0"; exit 1 ;;
esac
