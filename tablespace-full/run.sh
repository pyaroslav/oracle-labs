#!/usr/bin/env bash
# Oracle ORA-01653 lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need Docker.
# Companion to the post on ORA-01653 "unable to extend table" (26ai: "unable to increase tablespace").
#
#   MESSAGES  : a table, an index and a LOB each run a tablespace to its MAXSIZE (AUTOEXTEND ON). Asserted: ORA-01653
#               (26ai wording), ORA-01654, ORA-01691, and ORA-01536 for a quota. Then CREATE TABLE in the full
#               tablespace: it succeeds; the first row fails with ORA-01658, and the alert log says ORA-01652.
#   UNLIMITED : MAXSIZE UNLIMITED is 32 GB for a SMALLFILE datafile (8 KB blocks), 32 TB for BIGFILE. On a 48 MB
#               filesystem, the same ORA-01653: only the alert log says "No space left on device".
#   FRAG      : AUTOALLOCATE tablespace with MBs free in 64 KB holes. Asserted: ORA-01653 "by 1MB" while DBA_FREE_SPACE
#               shows the space; COALESCE changes nothing. UNIFORM 64K: the same holes are all used.
#   RECYCLEBIN: a dropped table's space is taken back silently when a new table needs it; FLASHBACK ... TO BEFORE
#               DROP then fails.
#   METRICS   : what DBA_TABLESPACE_USAGE_METRICS, DBA_FREE_SPACE and DBA_DATA_FILES said about each failure.
#   RESUMABLE : the statement waits instead of failing (DBA_RESUMABLE), finishes when MAXSIZE is raised, and fails
#               with ORA-30032 + ORA-01653 when the timeout runs out.
#
#   ./run.sh up | setup | messages | unlimited | frag | recyclebin | metrics | resumable | all | sql | down | destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-tablespace-full-lab
export LAB_PORT="${LAB_PORT:-1521}"

die() { echo "!! FAIL: $*" >&2; exit 1; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
run_app() { docker exec -i "$C" sqlplus -s -L "app/App_Passw0rd1@localhost:1521/FREEPDB1" "$@"; }
sig() { printf '%s\n' "$1" | grep -E "^$2=" | head -1 | cut -d= -f2- | tr -d '[:space:]'; }
# first error line for an ORA code, joined across SQL*Plus line wraps
ora() { printf '%s\n' "$1" | tr '\n' ' ' | sed 's/  */ /g' | grep -o "$2: [^H]*" | head -1 | sed 's/ ORA-[0-9][0-9][0-9][0-9][0-9].*//; s/ $//' || true; }
alert() { docker exec "$C" bash -c "f=\$(ls /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log); grep -E '$1' \$f | tail -${2:-1}"; }
app_script() { local f=$1; shift; docker exec -i "$C" bash -c "cat > /tmp/$f" < "scripts/$f"; run_app "@/tmp/$f" "$@" < /dev/null; }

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
  echo ">> Building the drill tablespaces (all SMALLFILE unless named BIG_BF) and user APP..."
  local t; t=$(printf "set heading off feedback off pages 0\nselect property_value from database_properties where property_name = 'DEFAULT_TBS_TYPE';\nexit\n" | run_sys | tr -d '[:space:]')
  echo "   DEFAULT_TBS_TYPE on this database: $t"
  run_sys < scripts/setup.sql >/dev/null || die "setup.sql failed"
  echo ">> Setup complete."
}

cmd_messages() {
  wait_healthy
  echo ">> AE_DATA, IX_DATA: 5 MB, AUTOEXTEND ON NEXT 1M MAXSIZE 12M. LOB_DATA: 12 MB. Quota on Q_DATA: 2 MB."
  local out; out=$(app_script messages.sql 2>&1 || true)
  local e1 e2 e3 e4
  e1=$(ora "$out" ORA-01653); e2=$(ora "$out" ORA-01654); e3=$(ora "$out" ORA-01691); e4=$(ora "$out" ORA-01536)
  printf '   table : %s\n   index : %s\n   LOB   : %s\n   quota : %s\n' "$e1" "$e2" "$e3" "$e4"
  printf '%s' "$e1" | grep -q 'unable to increase tablespace AE_DATA by 1MB during insert or update on table APP.T_AE' \
    || die "expected ORA-01653 'unable to increase tablespace AE_DATA by 1MB ...' for the table"
  printf '%s' "$e2" | grep -q 'unable to extend index APP.T_IX_PAD by 128 in tablespace IX_DATA' || die "expected ORA-01654 for the index"
  printf '%s' "$e3" | grep -q 'unable to extend lob segment APP.SYS_LOB.* in tablespace LOB_DATA' || die "expected ORA-01691 for the LOB segment"
  [ -n "$e4" ] || die "expected ORA-01536 for the quota"
  echo "   alert log, for the table:"
  alert 'ORA-01653: unable to increase tablespace AE_DATA' | sed 's/^/     /'
  echo ">> CREATE TABLE in the full AE_DATA, then the first row:"
  out=$(app_script deferred.sql 2>&1 || true)
  printf '%s\n' "$out" | grep -q 'Table created' || die "expected CREATE TABLE to succeed in the full tablespace"
  local e5; e5=$(ora "$out" ORA-01658)
  printf '   CREATE TABLE: Table created.\n   INSERT      : %s\n' "$e5"
  printf '%s' "$e5" | grep -q 'unable to create INITIAL extent for table T_LATER' || die "expected ORA-01658 on the first insert"
  local a; a=$(alert 'ORA-01652: unable to grow temp segment in tablespace AE_DATA')
  echo "   alert log, for the same INSERT:"
  printf '%s\n' "$a" | sed 's/^/     /'
  printf '%s' "$a" | grep -q 'AE_DATA' || die "expected an ORA-01652 line naming AE_DATA in the alert log"
}

cmd_unlimited() {
  wait_healthy
  echo ">> MAXSIZE UNLIMITED, as recorded in DBA_DATA_FILES:"
  local v; v=$(run_sys < scripts/metrics.sql)
  local sf bf; sf=$(sig "$v" D_BIG_SF | cut -d'|' -f2); bf=$(sig "$v" D_BIG_BF | cut -d'|' -f2)
  printf '   SMALLFILE: MAXBYTES = %s MB\n   BIGFILE  : MAXBYTES = %s MB\n' "$sf" "$bf"
  [ "$sf" = "32768" ] || die "expected 32768 MB for a smallfile datafile with MAXSIZE UNLIMITED, got $sf"
  [ "$bf" = "33554432" ] || die "expected 33554432 MB (32 TB) for a bigfile datafile, got $bf"
  echo ">> DISK_DATA: AUTOEXTEND ON NEXT 4M MAXSIZE UNLIMITED, its datafile on a 48 MB filesystem:"
  local out; out=$(app_script disk.sql 2>&1 || true)
  local e; e=$(ora "$out" ORA-01653)
  echo "   $e"
  printf '%s' "$e" | grep -q 'tablespace DISK_DATA' || die "expected ORA-01653 for DISK_DATA"
  docker exec "$C" df -h /u02/smallfs | tail -1 | awk '{print "   filesystem: "$2" size, "$4" left"}'
  echo "   alert log:"
  local a; a=$(alert 'No space left on device|ORA-27072' 2)
  printf '%s\n' "$a" | sed 's/^/     /'
  printf '%s' "$a" | grep -q 'No space left on device' || die "expected 'No space left on device' in the alert log"
}

cmd_frag() {
  wait_healthy
  echo ">> FRAG_DATA: 16 MB, AUTOALLOCATE. Filled with one-extent tables, every other one dropped:"
  local out; out=$(app_script frag.sql FRAG_DATA f 2>&1 || true)
  local h fm mk e
  h=$(sig "$out" HOLES); fm=$(sig "$out" FREE_MB); mk=$(sig "$out" MAX_KB); e=$(ora "$out" ORA-01653)
  printf '   free: %s MB in %s chunks, largest %s KB\n   a table growing into it: %s\n' "$fm" "$h" "$mk" "$e"
  printf '   it got %s MB; %s chunks still free\n' "$(sig "$out" GREW_MB)" "$(sig "$out" HOLES_AFTER)"
  [ "$mk" = "64" ] || die "expected the largest free chunk to be 64 KB, got $mk"
  printf '%s' "$e" | grep -q 'FRAG_DATA by 1MB' || die "expected ORA-01653 'by 1MB' with free space left"
  [ "$(sig "$out" HOLES_AFTER)" -gt 50 ] || die "expected most holes to stay free"
  echo ">> ALTER TABLESPACE FRAG_DATA COALESCE, then the same insert:"
  printf "alter session set container=FREEPDB1;\nalter tablespace frag_data coalesce;\nexit\n" | run_sys >/dev/null
  out=$(printf "begin for i in 1..10 loop insert into f_big select level, 'x' from dual connect by level <= 100; commit; end loop; end;\n/\nexit\n" | run_app 2>&1 || true)
  e=$(ora "$out" ORA-01653); echo "   $e"; [ -n "$e" ] || die "expected COALESCE not to help"
  echo ">> UNI_DATA: 16 MB, UNIFORM SIZE 64K. Same pattern:"
  out=$(app_script frag.sql UNI_DATA u 2>&1 || true)
  printf '   free: %s MB in %s chunks, largest %s KB\n' "$(sig "$out" FREE_MB)" "$(sig "$out" HOLES)" "$(sig "$out" MAX_KB)"
  printf '   the table got %s MB; %s chunks still free\n' "$(sig "$out" GREW_MB)" "$(sig "$out" HOLES_AFTER)"
  [ "$(sig "$out" HOLES_AFTER)" = "0" ] || die "expected every 64 KB hole to be used in the UNIFORM tablespace"
}

cmd_recyclebin() {
  wait_healthy
  echo ">> RB_DATA: 12 MB. A 6,000-row table is dropped (no PURGE):"
  local out; out=$(app_script recyclebin.sql before 2>&1)
  printf '   recycle bin: %s table, %s MB\n' "$(sig "$out" BIN)" "$(sig "$out" BIN_MB)"
  [ "$(sig "$out" BIN)" = "1" ] || die "expected the dropped table in the recycle bin"
  echo ">> A new table grows in RB_DATA until it fails:"
  out=$(app_script recyclebin_fill.sql 2>&1 || true)
  printf '   it got %s MB, then: %s\n' "$(sig "$out" NEW_MB)" "$(ora "$out" ORA-01653)"
  [ -n "$(ora "$out" ORA-01653)" ] || die "expected the new table to end with ORA-01653"
  awk -v m="$(sig "$out" NEW_MB)" 'BEGIN { exit !(m >= 10) }' || die "expected the new table to reuse the dropped table's space (>= 10 MB)"
  out=$(app_script recyclebin.sql after 2>&1)
  printf '   recycle bin now: %s tables\n   FLASHBACK TABLE archive_2025 TO BEFORE DROP: %s\n' "$(sig "$out" BIN)" "$(printf '%s\n' "$out" | grep -E '^FLASHBACK=' | cut -d= -f2-)"
  [ "$(sig "$out" BIN)" = "0" ] || die "expected the recycle bin to be emptied to make room"
  printf '%s\n' "$out" | grep -q '^FLASHBACK=ORA-38305' || die "expected FLASHBACK TO BEFORE DROP to fail with ORA-38305"
}

cmd_metrics() {
  wait_healthy
  echo ">> What the usual checks said about each tablespace that failed:"
  local v; v=$(run_sys < scripts/metrics.sql)
  printf '   %-10s %-22s %-24s %s\n' TABLESPACE "USAGE_METRICS %used" "DBA_FREE_SPACE MB/max KB" "DATA_FILES MB/MAXBYTES MB"
  local t
  for t in AE_DATA LOB_DATA DISK_DATA FRAG_DATA; do
    printf '   %-10s %-22s %-24s %s\n' "$t" "$(sig "$v" "M_$t" | cut -d'|' -f1)% of $(sig "$v" "M_$t" | cut -d'|' -f2) MB" \
      "$(sig "$v" "F_$t" | tr '|' '/')" "$(sig "$v" "D_$t" | tr '|' '/')"
  done
  local fr; fr=$(sig "$v" M_FRAG_DATA | cut -d'|' -f1)
  [ "$(sig "$v" M_AE_DATA | cut -d'|' -f1)" = "100" ] || die "expected AE_DATA at 100%"
  local lb; lb=$(sig "$v" M_LOB_DATA | cut -d'|' -f1)
  [ "$lb" -ge 70 ] && [ "$lb" -le 85 ] || die "expected LOB_DATA between 70% and 85% used, got $lb%"
  local lf; lf=$(sig "$v" F_LOB_DATA)
  awk -v f="${lf%%|*}" -v k="${lf##*|}" 'BEGIN { exit !(f >= 1 && f <= 4 && k < 8192) }' || die "expected 1-4 MB free in LOB_DATA, largest chunk under 8 MB (the extent the LOB asked for), got $lf"
  [ "$fr" -lt 70 ] || die "expected FRAG_DATA to look under 70% used, got $fr%"
  local dk; dk=$(sig "$v" M_DISK_DATA | cut -d'|' -f2)
  [ "$dk" -le 48 ] || die "expected USAGE_METRICS to size DISK_DATA by the filesystem (<= 48 MB), got $dk"
}

cmd_resumable() {
  wait_healthy
  echo ">> ALTER SESSION ENABLE RESUMABLE TIMEOUT 5, insert into the full AE_DATA:"
  local t0 t1 out; t0=$(date +%s%N); out=$(app_script resumable.sql 5 2>&1 || true); t1=$(date +%s%N)
  [ $(( (t1 - t0) / 1000000000 )) -ge 4 ] && [ $(( (t1 - t0) / 1000000000 )) -le 30 ] || die "expected the timeout to take about 5 s"
  printf '   after %ss:\n   %s\n   %s\n' "$(awk -v n=$(( (t1 - t0) / 1000000 )) 'BEGIN { printf "%.1f", n / 1000 }')" "$(ora "$out" ORA-30032)" "$(ora "$out" ORA-01653)"
  [ -n "$(ora "$out" ORA-30032)" ] || die "expected ORA-30032 after the resumable timeout"
  echo ">> TIMEOUT 120, same insert, watched from a second session:"
  docker exec -i "$C" bash -c "cat > /tmp/resumable.sql" < scripts/resumable.sql
  docker exec "$C" bash -c "sqlplus -s -L app/App_Passw0rd1@localhost:1521/FREEPDB1 @/tmp/resumable.sql 120 < /dev/null > /tmp/resumable.out 2>&1" &
  local bg=$! w=""
  for i in $(seq 1 100); do
    w=$(run_sys < scripts/resumable_watch.sql)
    [ "$(sig "$w" R_STATUS)" = "SUSPENDED" ] && break
    sleep 0.3
  done
  printf '   DBA_RESUMABLE: %s, name %s, error ORA-%s\n   V$SESSION.EVENT: %s\n' "$(sig "$w" R_STATUS)" "$(sig "$w" R_NAME | tr '~' ' ')" "$(sig "$w" R_ERR)" "$(sig "$w" R_EVENT | tr '~' ' ')"
  [ "$(sig "$w" R_STATUS)" = "SUSPENDED" ] || { wait "$bg" || true; die "expected the insert to be SUSPENDED"; }
  [ "$(sig "$w" R_ERR)" = "1653" ] || die "expected error 1653 in DBA_RESUMABLE"
  echo "   alert log:"; alert "resumable session .nightly load. was suspended" | sed 's/^/     /'
  echo ">> Raising MAXSIZE to 20M while it waits:"
  printf "alter session set container=FREEPDB1;\nalter database datafile '/opt/oracle/oradata/FREE/FREEPDB1/ae01.dbf' autoextend on next 1m maxsize 20m;\nexit\n" | run_sys >/dev/null
  wait "$bg" || true
  out=$(docker exec "$C" cat /tmp/resumable.out)
  printf '%s\n' "$out" | grep -E 'rows created|Commit complete|ORA-' | sed 's/^/   /'
  printf '%s\n' "$out" | grep -q '2000 rows created' || die "expected the suspended insert to finish after MAXSIZE was raised"
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  messages) cmd_messages ;;
  unlimited) cmd_unlimited ;;
  frag) cmd_frag ;;
  recyclebin) cmd_recyclebin ;;
  metrics) cmd_metrics ;;
  resumable) cmd_resumable ;;
  all) cmd_setup; cmd_messages; cmd_unlimited; cmd_frag; cmd_recyclebin; cmd_metrics; cmd_resumable; echo ">> All checks passed." ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,20p' "$0"; exit 1 ;;
esac
