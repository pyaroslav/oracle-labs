#!/usr/bin/env bash
# Oracle ORA-30036 lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need Docker.
# Companion to the post on ORA-30036 "unable to extend segment by 8 in undo tablespace".
#
#   OPENTXN   : a 40,000-row batch (21 MB of undo) fits in the 30 MB undo tablespace alone. With a forgotten
#               30,000-row transaction open in another session, the same batch fails with ORA-30036. V$TRANSACTION
#               names the holder; once it ends, the batch runs. The alert log has no ORA-30036; a trace file has a
#               once-a-day "ORA-30036 DIAGNOSTIC" that says it "does not indicate any error".
#   STEAL     : a report reading T while a batch job commits every 10,000 rows. The batch finishes; the report fails
#               with ORA-01555 because the batch reused (stole) the undo it needed.
#   GUARANTEE : the same pair with RETENTION GUARANTEE: the report finishes, the batch fails with ORA-30036. Then, with
#               no transaction open at all, a 1,000-row update fails too, until the undo is older than UNDO_RETENTION.
#   RESUMABLE : the statement waits (DBA_RESUMABLE SUSPENDED, error 30036) instead of failing, and finishes when the
#               datafile may grow.
#   GROW      : AUTOEXTEND ON, MAXSIZE UNLIMITED: the report and the batch both finish, and undo grows to keep
#               UNDO_RETENTION seconds of the batch's changes.
#   SHRINK    : the grown undo doesn't give the space back: RESIZE fails with ORA-03297 with nothing active, and
#               ALTER ROLLBACK SEGMENT ... SHRINK says "altered" and frees nothing. A new undo tablespace does it; the
#               old one can't be dropped (ORA-30013) until its last transaction has ended.
#
#   ./run.sh up | setup | opentxn | steal | guarantee | resumable | grow | shrink | all | sql | down | destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-undo-full-lab
export LAB_PORT="${LAB_PORT:-1521}"
PDBDIR=/opt/oracle/oradata/FREE/FREEPDB1

die() { echo "!! FAIL: $*" >&2; exit 1; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
run_app() { docker exec -i "$C" sqlplus -s -L "app/App_Passw0rd1@localhost:1521/FREEPDB1" "$@"; }
pdb_sys() { { echo "alter session set container=FREEPDB1;"; cat; echo "exit"; } | run_sys; }
sig() { printf '%s\n' "$1" | grep -E "^$2=" | head -1 | cut -d= -f2- | tr -d '\r\n\t' | sed 's/ *$//'; }
# first error line for an ORA code, joined across SQL*Plus line wraps
ora() { printf '%s\n' "$1" | tr '\n' ' ' | sed 's/  */ /g' | grep -o "$2: [^H]*" | head -1 | sed 's/ ORA-[0-9][0-9][0-9][0-9][0-9].*//; s/ $//' || true; }
state() { run_sys < scripts/state.sql; }
copy_scripts() { local f; for f in query.sql writer.sql holder.sql; do docker exec -i "$C" bash -c "cat > /tmp/$f" < "scripts/$f"; done; }
app_bg() { docker exec "$C" bash -c "sqlplus -s -L app/App_Passw0rd1@localhost:1521/FREEPDB1 @/tmp/$1 $2 $3 < /dev/null"; }
undo_file() { printf "set heading off feedback off pages 0\nselect file_name from dba_data_files where tablespace_name = (select value from v\$parameter where name = 'undo_tablespace');\n" | pdb_sys | grep dbf | tr -d '[:space:]'; }

wait_healthy() {
  for i in $(seq 1 90); do
    docker exec "$C" healthcheck.sh >/dev/null 2>&1 && return 0
    [ "$i" = 1 ] && echo "Waiting for the database to be ready..."
    sleep 5
  done
  die "timed out waiting for the database"
}

cmd_up() { docker compose up -d; wait_healthy; echo "Database is ready."; }

cmd_setup() {
  wait_healthy
  echo ">> FREEPDB1 (local undo): a new 30 MB undo tablespace, AUTOEXTEND OFF; UNDO_RETENTION = 60 (default 900);"
  echo "   user APP with T, 200,000 rows of 200 bytes."
  local out; out=$(run_sys < scripts/setup.sql) || { printf '%s\n' "$out"; die "setup.sql failed"; }
  printf '%s\n' "$out" | grep -E '^   \(' || true
  local s; s=$(state)
  printf '   undo tablespace: %s, %s MB, retention %s\n' "$(sig "$s" UNDO)" "$(sig "$s" FILE_MB)" "$(sig "$s" RETENTION)"
  [ "$(sig "$s" FILE_MB)" = "30" ] || die "expected a 30 MB undo tablespace"
  copy_scripts
  echo ">> Setup complete."
}

cmd_opentxn() {
  wait_healthy; copy_scripts
  echo ">> Control: the 40,000-row batch alone:"
  local out; out=$(printf "set feedback on\nupdate t set pad = rpad('b', 200, 'b') where id between 100001 and 140000;\nselect 'UNDO_MB='||round(used_ublk*8/1024,1) from v\$transaction;\ncommit;\nexit\n" | run_app 2>&1 || true)
  printf '   %s, %s MB of undo\n' "$(printf '%s\n' "$out" | grep -o '[0-9]* rows updated')" "$(sig "$out" UNDO_MB)"
  printf '%s\n' "$out" | grep -q '40000 rows updated' || die "expected the batch to fit when it runs alone"
  local n0; n0=$(sig "$(state)" NOSPACE)
  local a0; a0=$(docker exec "$C" bash -c 'grep -c "ORA-30036" /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log || true')
  echo ">> A forgotten transaction: 30,000 rows updated in another session, not committed. Then the same batch:"
  app_bg holder.sql 30000 45 > /dev/null & local bg=$!
  sleep 6
  out=$(printf "set heading off feedback off pages 0\nselect 'HOLDER='||s.sid||'|'||s.username||'|'||round(t.used_ublk*8/1024,1)||'|'||t.start_time from v\$transaction t join v\$session s on s.taddr = t.addr;\nset feedback on heading on\nupdate t set pad = rpad('c', 200, 'c') where id between 100001 and 140000;\nrollback;\nexit\n" | run_app 2>&1 || true)
  local h e; h=$(sig "$out" HOLDER); e=$(ora "$out" ORA-30036)
  printf '   V$TRANSACTION before the batch: SID %s, user %s, %s MB of undo, started %s\n' "$(cut -d'|' -f1 <<<"$h")" "$(cut -d'|' -f2 <<<"$h")" "$(cut -d'|' -f3 <<<"$h")" "$(cut -d'|' -f4- <<<"$h")"
  printf '   batch: %s\n' "$e"
  printf '%s' "$e" | grep -q "unable to extend segment by 8 in undo tablespace 'UNDO_" || { wait "$bg" || true; die "expected ORA-30036 for the batch while the other transaction is open"; }
  printf '   V$UNDOSTAT NOSPACEERRCNT: %s -> %s\n' "$n0" "$(sig "$(state)" NOSPACE)"
  [ "$(sig "$(state)" NOSPACE)" -gt "$n0" ] || die "expected NOSPACEERRCNT to go up"
  echo ">> The forgotten transaction ends (rollback). The same batch again:"
  wait "$bg" || true
  out=$(printf "set feedback on\nupdate t set pad = rpad('d', 200, 'd') where id between 100001 and 140000;\ncommit;\nexit\n" | run_app 2>&1 || true)
  printf '   %s\n' "$(printf '%s\n' "$out" | grep -o '[0-9]* rows updated' || ora "$out" ORA-30036)"
  printf '%s\n' "$out" | grep -q '40000 rows updated' || die "expected the batch to run once the holder ended"
  echo ">> Where ORA-30036 was written:"
  local a t; a=$(docker exec "$C" bash -c 'grep -c "ORA-30036" /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log || true')
  t=$(docker exec "$C" bash -c 'grep -l "ORA-30036 DIAGNOSTIC" /opt/oracle/diag/rdbms/free/FREE/trace/*.trc 2>/dev/null | head -1')
  printf '   alert log: %s new lines\n' "$((a - a0))"
  [ "$a" = "$a0" ] || die "expected no new ORA-30036 in the alert log"
  [ -n "$t" ] || die "expected an ORA-30036 DIAGNOSTIC trace file"
  printf '   %s:\n' "$(basename "$t")"
  docker exec "$C" bash -c "grep -E 'most once every 24 hours|does not indicate any error|^Reason:' $t | head -3" | sed 's/^ */     /'
}

pair() {  # report + batch job at the same time, both inside the container; prints QUERY= and WRITER= lines
  docker exec "$C" bash -c '
    c="sqlplus -s -L app/App_Passw0rd1@localhost:1521/FREEPDB1"
    $c @/tmp/query.sql 20 < /dev/null > /tmp/pair-q.out 2>&1 &
    sleep 3
    $c @/tmp/writer.sql < /dev/null > /tmp/pair-w.out 2>&1
    wait
    grep -h -E "^(WRITER|QUERY)=" /tmp/pair-w.out /tmp/pair-q.out' || true
}

cmd_steal() {
  wait_healthy; copy_scripts
  local s0; s0=$(state)
  echo ">> A report reads T for 20 s; meanwhile a batch rewrites T 3 times, committing every 10,000 rows (NOGUARANTEE):"
  local out; out=$(pair | tr '~' ' ')
  printf '   batch : %s\n   report: %s\n' "$(printf '%s\n' "$out" | grep '^WRITER=' | cut -d= -f2-)" "$(printf '%s\n' "$out" | grep '^QUERY=' | cut -d= -f2-)"
  printf '%s\n' "$out" | grep -q '^WRITER=OK 60' || die "expected the batch to finish all 60 commits"
  printf '%s\n' "$out" | grep -q '^QUERY=ORA-01555' || die "expected the report to fail with ORA-01555"
  local s1; s1=$(state)
  printf '   V$UNDOSTAT: UNXPSTEALCNT +%s, SSOLDERRCNT +%s\n' $(( $(sig "$s1" UNXPSTEAL) - $(sig "$s0" UNXPSTEAL) )) $(( $(sig "$s1" SSOLD) - $(sig "$s0" SSOLD) ))
  [ $(( $(sig "$s1" UNXPSTEAL) - $(sig "$s0" UNXPSTEAL) )) -gt 0 ] || die "expected unexpired undo to be stolen"
}

cmd_guarantee() {
  wait_healthy; copy_scripts
  echo ">> The same report and batch, after ALTER TABLESPACE ... RETENTION GUARANTEE:"
  local u; u=$(sig "$(state)" UNDO)
  echo "alter tablespace $u retention guarantee;" | pdb_sys > /dev/null
  local out; out=$(pair | tr '~' ' ')
  printf '   batch : %s\n   report: %s\n' "$(printf '%s\n' "$out" | grep '^WRITER=' | cut -d= -f2-)" "$(printf '%s\n' "$out" | grep '^QUERY=' | cut -d= -f2-)"
  printf '%s\n' "$out" | grep -q '^WRITER=ORA-30036' || die "expected the batch to fail with ORA-30036 under GUARANTEE"
  printf '%s\n' "$out" | grep -q '^QUERY=OK' || die "expected the report to finish under GUARANTEE"
  echo ">> No transaction open anywhere. A 1,000-row update (about 0.5 MB of undo):"
  local s; s=$(state)
  out=$(printf "set feedback on\nupdate t set pad = rpad('g', 200, 'g') where id <= 1000;\nrollback;\nexit\n" | run_app 2>&1 || true)
  printf '   open transactions: %s; undo: %s MB unexpired, %s MB expired\n   update: %s\n' "$(sig "$s" TXNS)" "$(sig "$s" EXT_UNEXPIRED)" "$(s2=$(sig "$s" EXT_EXPIRED); echo "${s2:-0}")" "$(ora "$out" ORA-30036)"
  [ "$(sig "$s" TXNS)" = "0" ] || die "expected no open transactions"
  [ -n "$(ora "$out" ORA-30036)" ] || die "expected even a small update to fail while all undo is unexpired"
  echo ">> Retrying it every 5 s until the committed undo expires (UNDO_RETENTION = 60 s; tuned retention now $(sig "$s" TUNED) s):"
  local t0=$SECONDS ok=""
  while [ $((SECONDS - t0)) -lt 600 ]; do
    out=$(printf "set feedback on\nupdate t set pad = rpad('g', 200, 'g') where id <= 1000;\nrollback;\nexit\n" | run_app 2>&1 || true)
    printf '%s\n' "$out" | grep -q '1000 rows updated' && { ok=1; break; }
    sleep 5
  done
  [ -n "$ok" ] || die "expected the update to work once the undo expired (gave up after $((SECONDS - t0)) s)"
  printf '   it worked after %s s (tuned retention then: %s s)\n' $((SECONDS - t0)) "$(sig "$(state)" TUNED)"
  echo "alter tablespace $u retention noguarantee;" | pdb_sys > /dev/null
}

cmd_resumable() {
  wait_healthy
  local f; f=$(undo_file)
  echo ">> ENABLE RESUMABLE TIMEOUT 120, then one UPDATE of all 200,000 rows (about 105 MB of undo) in the 30 MB undo:"
  docker exec "$C" bash -c "sqlplus -s -L app/App_Passw0rd1@localhost:1521/FREEPDB1 > /tmp/resumable.out 2>&1 <<'X'
set feedback on
alter session enable resumable timeout 120 name 'nightly batch';
update t set pad = rpad('r', 200, 'r');
rollback;
exit
X" & local bg=$! w=""
  for i in $(seq 1 60); do
    w=$(run_sys < scripts/resumable_watch.sql)
    [ "$(sig "$w" R_STATUS)" = "SUSPENDED" ] && break
    sleep 0.5
  done
  printf '   DBA_RESUMABLE: %s, error %s\n' "$(sig "$w" R_STATUS)" "ORA-$(sig "$w" R_ERR)"
  [ "$(sig "$w" R_STATUS)" = "SUSPENDED" ] || { wait "$bg" || true; die "expected the update to be SUSPENDED"; }
  [ "$(sig "$w" R_ERR)" = "30036" ] || die "expected error 30036 in DBA_RESUMABLE"
  echo "   alert log:"
  docker exec "$C" bash -c "grep -A1 \"resumable session 'nightly batch' was suspended\" /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log | tail -2" | sed 's/^/     /'
  echo ">> AUTOEXTEND ON MAXSIZE 200M while it waits:"
  echo "alter database datafile '$f' autoextend on next 8m maxsize 200m;" | pdb_sys > /dev/null
  wait "$bg" || true
  local out; out=$(docker exec "$C" cat /tmp/resumable.out)
  printf '   %s\n' "$(printf '%s\n' "$out" | grep -o '200000 rows updated' || echo 'no')"
  printf '%s\n' "$out" | grep -q '200000 rows updated' || die "expected the suspended update to finish"
  printf '   undo datafile now %s MB\n' "$(sig "$(state)" FILE_MB)"
}

cmd_grow() {
  wait_healthy; copy_scripts
  local f; f=$(undo_file)
  echo "alter database datafile '$f' autoextend on next 8m maxsize unlimited;" | pdb_sys > /dev/null
  local s0; s0=$(state)
  printf '>> AUTOEXTEND ON, MAXSIZE UNLIMITED (stored as %s MB: undo tablespaces are BIGFILE on this build). Undo now %s MB.\n' "$(sig "$s0" MAX_MB)" "$(sig "$s0" FILE_MB)"
  echo ">> The same report and batch (NOGUARANTEE):"
  local out; out=$(pair | tr '~' ' ')
  printf '   batch : %s\n   report: %s\n' "$(printf '%s\n' "$out" | grep '^WRITER=' | cut -d= -f2-)" "$(printf '%s\n' "$out" | grep '^QUERY=' | cut -d= -f2-)"
  printf '%s\n' "$out" | grep -q '^WRITER=OK 60' || die "expected the batch to finish"
  printf '%s\n' "$out" | grep -q '^QUERY=OK' || die "expected the report to finish once undo can grow"
  local s1; s1=$(state)
  printf '   undo datafile: %s MB -> %s MB (%s MB of it unexpired)\n' "$(sig "$s0" FILE_MB)" "$(sig "$s1" FILE_MB)" "$(sig "$s1" EXT_UNEXPIRED)"
  [ "$(sig "$s1" FILE_MB)" -ge 250 ] || die "expected the undo datafile to grow past 250 MB"
}

cmd_shrink() {
  wait_healthy; copy_scripts
  local f u; f=$(undo_file); u=$(sig "$(state)" UNDO)
  echo ">> The grown undo, with nothing running:"
  local t0 s; s=$(state)
  printf '   %s: %s MB file; %s open transactions, %s MB unexpired, %s MB expired\n' "$u" "$(sig "$s" FILE_MB)" "$(sig "$s" TXNS)" "$(sig "$s" EXT_UNEXPIRED)" "$(s2=$(sig "$s" EXT_EXPIRED); echo "${s2:-0}")"
  echo ">> ALTER DATABASE DATAFILE ... RESIZE 30M:"
  local out; out=$(echo "alter database datafile '$f' resize 30m;" | pdb_sys 2>&1 || true)
  printf '   %s\n' "$(ora "$out" ORA-03297)"
  [ -n "$(ora "$out" ORA-03297)" ] || die "expected ORA-03297 on the resize"
  echo ">> ALTER ROLLBACK SEGMENT ... SHRINK on every undo segment, then the resize again:"
  out=$(pdb_sys 2>&1 <<E || true
set serveroutput on feedback off
declare n pls_integer := 0;
begin
  for r in (select segment_name from dba_rollback_segs where tablespace_name = '$u') loop
    execute immediate 'alter rollback segment "' || r.segment_name || '" shrink'; n := n + 1;
  end loop;
  dbms_output.put_line('SHRUNK=' || n);
end;
/
alter database datafile '$f' resize 30m;
E
)
  printf '   %s segments "altered"; resize: %s\n' "$(sig "$out" SHRUNK)" "$(ora "$out" ORA-03297)"
  [ -n "$(ora "$out" ORA-03297)" ] || die "expected the shrink not to make the resize possible"
  local nu; nu=$([ "$u" = UNDO_A ] && echo UNDO_B || echo UNDO_A)
  echo ">> The way out: a new 30 MB undo tablespace $nu, switch to it, drop $u. One small transaction is still open in $u:"
  app_bg holder.sql 100 20 > /dev/null & local bg=$!
  sleep 4
  out=$(pdb_sys 2>&1 <<E || true
create undo tablespace $nu datafile '$PDBDIR/$(echo "$nu" | tr 'A-Z' 'a-z')01.dbf' size 30m autoextend off;
alter system set undo_tablespace = $nu;
drop tablespace $u including contents and datafiles;
E
)
  printf '   drop right after the switch: %s\n' "$(ora "$out" ORA-30013)"
  [ -n "$(ora "$out" ORA-30013)" ] || { wait "$bg" || true; die "expected ORA-30013 while a transaction still uses $u"; }
  wait "$bg" || true
  echo ">> The transaction has ended. Retrying the drop every 5 s:"
  t0=$SECONDS; local ok=""
  while [ $((SECONDS - t0)) -lt 240 ]; do
    out=$(echo "drop tablespace $u including contents and datafiles;" | pdb_sys 2>&1 || true)
    printf '%s\n' "$out" | grep -q 'Tablespace dropped' && { ok=1; break; }
    sleep 5
  done
  printf '   dropped %s s after the transaction ended\n' $((SECONDS - t0))
  [ -n "$ok" ] || die "expected the old undo tablespace to drop once its transactions ended"
  s=$(state); printf '   undo tablespace now: %s, %s MB\n' "$(sig "$s" UNDO)" "$(sig "$s" FILE_MB)"
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  opentxn) cmd_opentxn ;;
  steal) cmd_steal ;;
  guarantee) cmd_guarantee ;;
  resumable) cmd_resumable ;;
  grow) cmd_grow ;;
  shrink) cmd_shrink ;;
  all) cmd_setup; cmd_opentxn; cmd_steal; cmd_guarantee; cmd_resumable; cmd_grow; cmd_shrink; echo ">> All checks passed." ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,24p' "$0"; exit 1 ;;
esac
