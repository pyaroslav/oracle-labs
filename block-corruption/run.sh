#!/usr/bin/env bash
# Block corruption lab — driver. ORA-01578 (a block damaged on disk) and ORA-26040 (a NOLOGGING load after an RMAN
# restore) on Oracle AI Database 26ai Free. Everything runs via `docker exec`, so you only need Docker.
# Companion to the post on ORA-01578 and NOLOGGING.
#
#   SETUP    : `up` turns on ARCHIVELOG mode with a recovery area (one restart). Every drill then recreates the
#              tablespace LAB (its own datafile) with APP.ORDERS (5000 rows, primary key), FORCE LOGGING off for the
#              CDB and the PDB (the default), deletes the old backups and backs up the LAB datafile.
#   CHECKSUM : 200 random bytes written into the block that holds ORDERS row 100. Asserted: COUNT(*) still returns
#              5000 (the plan reads the primary-key index); a full scan and the row itself fail with ORA-01578 naming
#              the block; V$DATABASE_BLOCK_CORRUPTION lists it as CHECKSUM; the alert log has ORA-01578; a backup of
#              the file fails with ORA-19566; VALIDATE says FAILED; RECOVER ... BLOCK repairs it from the backup, and
#              the next backup works.
#   NOLOGGING: after the backup, a NOLOGGING direct-path load (20000 rows) and a NOLOGGING index, then one normal
#              row. Asserted: REPORT UNRECOVERABLE lists the file; the file is lost, restored and recovered with no
#              error or warning in the RMAN output; the logged row is back; the loaded table and the index fail with
#              ORA-26040 (no ORA-01578); V$DATABASE_BLOCK_CORRUPTION is empty while V$NONLOGGED_BLOCK lists the
#              blocks; VALIDATE says OK (the blocks are only "marked corrupt"); the next backup succeeds;
#              RECOVER ... BLOCK reports success and changes nothing; the alert log has no ORA-26040; an index
#              rebuild fixes the index, and the table's rows are gone until they are loaded again.
#   REDO     : the same 20000-row direct-path insert into a NOLOGGING table and a LOGGING table. Asserted: the
#              NOLOGGING one writes less than a tenth of the redo.
#   PROTECT  : the two ways to keep a NOLOGGING load. Asserted: a backup of the file right after the load clears
#              REPORT UNRECOVERABLE, and after a restore all the rows are there; ALTER PLUGGABLE DATABASE FORCE LOGGING
#              inside the PDB fails with ORA-65118, ALTER PLUGGABLE DATABASE ENABLE FORCE LOGGING works, the table
#              still says NOLOGGING but the load is logged, and after a restore all the rows are there.
#
#   ./run.sh up         # start the container and turn on ARCHIVELOG (first run pulls the image)
#   ./run.sh checksum | nologging | redo | protect
#   ./run.sh all        # every drill, about a minute
#   ./run.sh sql        # SQL*Plus as SYSDBA in FREEPDB1
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-block-corruption-lab
export LAB_PORT="${LAB_PORT:-1521}"
DF=/opt/oracle/oradata/FREE/FREEPDB1/lab01.dbf
FRA=/opt/oracle/oradata/FRA
ALERT=/opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log
F=""

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
# sys: SQL*Plus as SYSDBA (bequeath) in the CDB root; pdb: the same in FREEPDB1. Never fail the script.
sys() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L / as sysdba 2>&1 || true; }
pdb() { { echo "alter session set container = FREEPDB1;"; cat; } | sys; }
pval() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | pdb | sed 's/^[ \t]*//;s/[ \t\r]*$//' |
         grep -v '^$' | grep -v '^Session altered' | head -1; }
rman_do() { printf '%s\nexit\n' "$1" | docker exec -i "$C" rman target / 2>&1 || true; }
ora() { printf '%s\n' "$1" | grep -oE 'ORA-[0-9]{5}' | head -1 || true; }
sig() { printf '%s\n' "$1" | tr -d '\r' | grep -o "$2=[^ ]*" | head -1 | cut -d= -f2- || true; }
alert_count() { docker exec "$C" bash -c "grep -c '$1' $ALERT || true"; }
block_of() { pval "select dbms_rowid.rowid_block_number(rowid) from app.orders where id = $1;"; }
unrecoverable() { rman_do "report unrecoverable;" | grep -cE "^$F +full or incremental" || true; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

archivelog_on() {
  [ "$(printf 'set heading off feedback off\nselect log_mode from v$database;\n' | sys | tr -d ' \n')" = ARCHIVELOG ] && return 0
  echo "Turning on ARCHIVELOG mode (one restart)..."
  docker exec "$C" mkdir -p "$FRA"
  printf '%s\n' "alter system set db_recovery_file_dest_size = 6G;" "alter system set db_recovery_file_dest = '$FRA';" \
    "shutdown immediate" "startup mount" "alter database archivelog;" "alter database open;" \
    "alter pluggable database all open;" "alter pluggable database all save state;" | sys >/dev/null
  wait_healthy >/dev/null
  [ "$(printf 'set heading off feedback off\nselect log_mode from v$database;\n' | sys | tr -d ' \n')" = ARCHIVELOG ] ||
    die "ARCHIVELOG mode didn't turn on"
}

reset() {
  local m
  m=$(docker exec -i "$C" sqlplus -s -L / as sysdba < scripts/setup.sql 2>&1)
  F=$(sig "$m" FILE)
  [ -n "$F" ] && [ "$(sig "$m" ORDERS)" = 5000 ] && [ "$(sig "$m" LOG_MODE)" = ARCHIVELOG ] &&
    [ "$(sig "$m" PDB_FORCE)" = NO ] && [ "$(sig "$m" CDB_FORCE)" = NO ] || die "setup: $m"
  m=$(rman_do "delete noprompt backup; delete noprompt archivelog all; backup datafile $F;")
  printf '%s\n' "$m" | grep -q 'Finished backup' || die "baseline backup: $m"
}

# corrupt <block>: write 200 random bytes into the middle of a block of the LAB datafile, after a checkpoint, and
# drop the clean copy from the buffer cache, so the next read comes from disk
corrupt() {
  printf 'alter system checkpoint;\n' | sys >/dev/null
  docker exec "$C" bash -c "dd if=/dev/urandom of=$DF bs=1 seek=\$(( $1 * 8192 + 3000 )) count=200 conv=notrunc 2>/dev/null"
  printf 'alter system flush buffer_cache;\n' | sys >/dev/null
}

# lose_and_restore: the LAB datafile is lost (taken offline, deleted), restored and recovered with RMAN, brought back
# online. The RMAN output is left in $RESTORE_OUT.
lose_and_restore() {
  printf '%s\n' "alter system archive log current;" | sys >/dev/null
  printf '%s\n' "alter database datafile $F offline;" | pdb >/dev/null
  docker exec "$C" rm -f "$DF"
  RESTORE_OUT=$(rman_do "restore datafile $F; recover datafile $F;")
  printf '%s\n' "$RESTORE_OUT" | grep -q 'Finished recover' || die "restore/recover: $RESTORE_OUT"
  local o; o=$(printf '%s\n' "alter database datafile $F online;" | pdb)
  [ -z "$(ora "$o")" ] || die "datafile online: $o"
}

# load <table> <rows> <tag>: create a NOLOGGING table in LAB and fill it with a direct-path insert
load() {
  local o
  o=$(printf '%s\n' "create table app.$1 (id number, payload varchar2(200)) tablespace lab nologging;" \
    "insert /*+ append */ into app.$1 select level, rpad('$3 ' || level, 200, 'y') from dual connect by level <= $2;" \
    "commit;" | pdb)
  [ -z "$(ora "$o")" ] || die "load $1: $o"
}

cmd_checksum() {
  echo "== CHECKSUM: 200 random bytes written into the block that holds ORDERS row 100"
  reset
  local b a0 o
  b=$(block_of 100); a0=$(alert_count 'ORA-01578')
  corrupt "$b"
  o=$(pval "select count(*) from app.orders;")
  [ "$o" = 5000 ] || die "COUNT(*) after the damage: $o"
  o=$(printf '%s\n' "delete plan_table;" "explain plan for select count(*) from app.orders;" \
      "select operation || ' ' || options from plan_table;" | pdb | grep -o 'INDEX FAST FULL SCAN' || true)
  [ -n "$o" ] || die "COUNT(*) plan isn't an index fast full scan"
  ok "COUNT(*) still says 5000: the plan is an INDEX FAST FULL SCAN of the primary key, it never reads the table"
  o=$(printf 'select /*+ full(o) */ count(*) from app.orders o;\n' | pdb)
  printf '%s\n' "$o" | grep -q "ORA-01578: ORACLE data block corrupted (file # $F, block # $b)" || die "full scan: $o"
  o=$(printf 'select note from app.orders where id = 100;\n' | pdb)
  [ "$(ora "$o")" = ORA-01578 ] || die "row 100: $o"
  ok "a full scan and row 100: ORA-01578: ORACLE data block corrupted (file # $F, block # $b)"
  o=$(pval "select corruption_type from v\$database_block_corruption where file# = $F and block# = $b;")
  [ "$o" = CHECKSUM ] || die "V\$DATABASE_BLOCK_CORRUPTION: '$o'"
  [ "$(alert_count 'ORA-01578')" -gt "$a0" ] || die "no ORA-01578 in the alert log"
  ok "V\$DATABASE_BLOCK_CORRUPTION lists block $b (CHECKSUM); the alert log has ORA-01578"
  o=$(rman_do "backup datafile $F;")
  printf '%s\n' "$o" | grep -q 'ORA-19566: exceeded limit of 0 corrupt blocks' || die "backup: $o"
  ok "the next backup of the file fails: ORA-19566: exceeded limit of 0 corrupt blocks"
  o=$(rman_do "validate datafile $F;" | awk -v f="$F" '$1 == f {print $2; exit}')
  [ "$o" = FAILED ] || die "VALIDATE: $o"
  ok "VALIDATE DATAFILE $F: FAILED"
  o=$(rman_do "recover datafile $F block $b;")
  printf '%s\n' "$o" | grep -q 'Finished recover' || die "block recover: $o"
  o=$(pval "select substr(note, 1, 9) from app.orders where id = 100;")
  [ "$o" = "order 100" ] || die "row 100 after block recovery: $o"
  [ "$(pval "select count(*) from v\$database_block_corruption;")" = 0 ] || die "corruption still listed"
  rman_do "backup datafile $F;" | grep -q 'Finished backup' || die "backup after the repair"
  ok "RECOVER DATAFILE $F BLOCK $b: row 100 is back, the corruption list is empty, the next backup works"
}

cmd_nologging() {
  echo "== NOLOGGING: a NOLOGGING load after the last backup, then the datafile is lost and restored"
  reset
  local a0 o n
  a0=$(alert_count 'ORA-26040')
  load staging 20000 load
  o=$(printf '%s\n' "create index app.orders_note_ix on app.orders(note) tablespace lab nologging;" \
      "insert into app.orders values (5001, 'a normal row, after the load');" "commit;" | pdb)
  [ -z "$(ora "$o")" ] || die "index / row: $o"
  [ "$(unrecoverable)" = 1 ] || die "REPORT UNRECOVERABLE doesn't list file $F"
  [ -n "$(pval "select unrecoverable_time from v\$datafile where file# = $F;")" ] || die "UNRECOVERABLE_TIME empty"
  ok "before the loss: REPORT UNRECOVERABLE lists file $F, V\$DATAFILE.UNRECOVERABLE_TIME is set"
  lose_and_restore
  [ -z "$(ora "$RESTORE_OUT")" ] || die "restore output has an error: $RESTORE_OUT"
  printf '%s\n' "$RESTORE_OUT" | grep -qiE 'nonlog|unrecover|warn|corrupt' && die "restore output mentions it: $RESTORE_OUT"
  ok "restore + recover: 'Finished recover', no error or warning in the RMAN output"
  o=$(pval "select /*+ full(o) */ count(*) from app.orders o;")
  [ "$o" = 5001 ] || die "ORDERS after the restore: $o"
  ok "ORDERS (logged) is complete: 5001 rows, the row added after the load included"
  o=$(printf 'select count(*) from app.staging;\n' | pdb)
  [ "$(ora "$o")" = ORA-26040 ] || die "STAGING: $o"
  printf '%s\n' "$o" | grep -q 'ORA-01578' && die "ORA-01578 with the NOLOGGING block: $o"
  ok "STAGING: $(printf '%s\n' "$o" | grep -o 'ORA-26040: Data block (file # [0-9]*, block # [0-9]*)') ... (no ORA-01578)"
  o=$(printf "select /*+ index(o orders_note_ix) */ count(*) from app.orders o where note like 'order 1%%';\n" | pdb)
  [ "$(ora "$o")" = ORA-26040 ] || die "index: $o"
  ok "the NOLOGGING index: ORA-26040"
  [ "$(pval "select count(*) from v\$database_block_corruption;")" = 0 ] || die "V\$DATABASE_BLOCK_CORRUPTION not empty"
  n=$(pval "select sum(blocks) from v\$nonlogged_block where file# = $F;")
  [ "${n:-0}" -gt 0 ] || die "V\$NONLOGGED_BLOCK empty"
  ok "V\$DATABASE_BLOCK_CORRUPTION: no rows; V\$NONLOGGED_BLOCK: $n blocks"
  o=$(rman_do "validate datafile $F;" | awk -v f="$F" '$1 == f {print $2, $3; exit}')
  [ "${o%% *}" = OK ] && [ "${o##* }" -gt 0 ] || die "VALIDATE: $o"
  ok "VALIDATE DATAFILE $F: OK (${o##* } blocks 'marked corrupt', 0 failing)"
  rman_do "backup datafile $F;" | grep -q 'Finished backup' || die "backup after the restore"
  ok "the next backup succeeds, and carries the unreadable blocks"
  local b; b=$(pval "select min(block#) from v\$nonlogged_block where file# = $F;")
  rman_do "recover datafile $F block $b;" | grep -q 'Finished recover' || die "block recover"
  [ "$(ora "$(printf 'select count(*) from app.staging;\n' | pdb)")" = ORA-26040 ] || die "block recovery changed it"
  ok "RECOVER DATAFILE $F BLOCK $b: 'Finished recover', and STAGING still fails with ORA-26040"
  [ "$(alert_count 'ORA-26040')" = "$a0" ] || die "ORA-26040 in the alert log"
  ok "the alert log has no ORA-26040"
  o=$(printf '%s\n' "alter index app.orders_note_ix rebuild;" \
      "select /*+ index(o orders_note_ix) */ count(*) from app.orders o where note like 'order 1%';" | pdb)
  [ -z "$(ora "$o")" ] || die "index rebuild: $o"
  o=$(printf '%s\n' "truncate table app.staging;" "select count(*) from app.staging;" | pdb)
  [ -z "$(ora "$o")" ] || die "truncate: $o"
  ok "the fix: the index rebuilds from the table; STAGING is truncated (0 rows) and has to be loaded again"
}

cmd_redo() {
  echo "== REDO: the same 20000-row direct-path insert, NOLOGGING vs LOGGING"
  reset
  local o nl lg
  o=$(pdb <<'EOF'
set heading off feedback off verify off
create table app.t_nolog (id number, payload varchar2(200)) tablespace lab nologging;
create table app.t_log (id number, payload varchar2(200)) tablespace lab logging;
col v new_value r0
select value v from v$mystat join v$statname using (statistic#) where name = 'redo size';
insert /*+ append */ into app.t_nolog select level, rpad('x', 200, 'y') from dual connect by level <= 20000;
commit;
select 'REDO_NL=' || (value - &r0) from v$mystat join v$statname using (statistic#) where name = 'redo size';
select value v from v$mystat join v$statname using (statistic#) where name = 'redo size';
insert /*+ append */ into app.t_log select level, rpad('x', 200, 'y') from dual connect by level <= 20000;
commit;
select 'REDO_LG=' || (value - &r0) from v$mystat join v$statname using (statistic#) where name = 'redo size';
EOF
)
  nl=$(sig "$o" REDO_NL); lg=$(sig "$o" REDO_LG)
  [ -n "$nl" ] && [ -n "$lg" ] && [ $(( nl * 10 )) -lt "$lg" ] || die "redo: $o"
  ok "redo for 20000 rows: NOLOGGING $nl bytes, LOGGING $lg bytes ($(( lg / nl ))x)"
}

cmd_protect() {
  echo "== PROTECT: a backup right after the load, and FORCE LOGGING"
  reset
  local o
  load staging 17000 load
  [ "$(unrecoverable)" = 1 ] || die "REPORT UNRECOVERABLE doesn't list file $F"
  rman_do "backup datafile $F;" | grep -q 'Finished backup' || die "backup after the load"
  [ "$(unrecoverable)" = 0 ] || die "REPORT UNRECOVERABLE still lists file $F after the backup"
  lose_and_restore
  o=$(pval "select count(*) from app.staging;")
  [ "$o" = 17000 ] || die "STAGING after restore: $o"
  ok "a backup right after the load: REPORT UNRECOVERABLE is clear, and after a restore all 17000 rows are there"
  o=$(printf 'alter pluggable database force logging;\n' | pdb)
  [ "$(ora "$o")" = ORA-65118 ] || die "PDB FORCE LOGGING: $o"
  o=$(printf 'alter pluggable database enable force logging;\n' | pdb)
  [ -z "$(ora "$o")" ] && [ "$(pval "select force_logging from dba_pdbs;")" = YES ] || die "ENABLE FORCE LOGGING: $o"
  ok "in the PDB: ALTER PLUGGABLE DATABASE FORCE LOGGING -> ORA-65118; ... ENABLE FORCE LOGGING works"
  load stage2 12345 s2
  [ "$(pval "select logging from dba_tables where owner = 'APP' and table_name = 'STAGE2';")" = NO ] || die "LOGGING attr"
  [ "$(unrecoverable)" = 0 ] || die "REPORT UNRECOVERABLE lists file $F under FORCE LOGGING"
  lose_and_restore
  o=$(pval "select count(*) from app.stage2;")
  [ "$o" = 12345 ] || die "STAGE2 after restore: $o"
  ok "under FORCE LOGGING a table that says NOLOGGING is logged anyway: nothing unrecoverable, 12345 of 12345 rows back"
}

cmd_all() {
  local t0=$SECONDS
  cmd_checksum; cmd_nologging; cmd_redo; cmd_protect
  echo "== ALL DRILLS PASSED in $(( SECONDS - t0 )) s"
}

case "${1:-}" in
  up) docker compose up -d; wait_healthy; archivelog_on ;;
  checksum|nologging|redo|protect) wait_healthy >/dev/null; archivelog_on; "cmd_$1" ;;
  all) wait_healthy; archivelog_on; cmd_all ;;
  sql) docker exec -it "$C" bash -c "echo 'alter session set container = FREEPDB1;' > /tmp/pdb.sql; sqlplus / as sysdba @/tmp/pdb.sql" ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,32p' "$0"; exit 1 ;;
esac
