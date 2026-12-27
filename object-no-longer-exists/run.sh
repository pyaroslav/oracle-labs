#!/usr/bin/env bash
# Oracle ORA-08103 lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need Docker.
# Companion to the post on ORA-08103 "object no longer exists".
#
# Every drill: a reader fetches 100 rows of a full scan and waits; another session runs DDL (and sometimes loads new
# rows); then the reader fetches the rest. The original rows say 'x', rows loaded after the DDL say 'z'.
#
#   TRUNCATE  : the reader fails part-way with ORA-08103 when it goes back to the segment's extent map: soon through
#               the buffer cache, later by direct path. If it never needs to (1 MB extents, direct path), it returns
#               every OLD row of a table that is already empty. Truncate and reload, and that reader fails too.
#               No reader ever returns a 'z' row.
#   EXTENTS   : where the buffered reader fails moves with the extent size (64 KB vs 1 MB uniform). With 8 MB extents
#               (4 extents for the whole table) it never fails.
#   ONLINE    : MOVE ONLINE breaks the reader like TRUNCATE does. An index-driven reader survives REBUILD ONLINE until
#               the old index space is reused; COALESCE is safe.
#   PARTITION : DDL on a partition the reader hasn't reached yet fails it there, after the earlier partitions were read.
#               A pruned reader is fine. EXCHANGE: the reader follows the old segment, now the staging table.
#   SHRINK    : SHRINK SPACE that moves rows gives ORA-10632 "invalid ROWID", and WHEN OTHERS doesn't catch it.
#               SHRINK SPACE COMPACT is safe.
#   EVIDENCE  : nothing in the alert log; a trace file per failed reader; VALIDATE STRUCTURE and DBVERIFY are clean;
#               AS OF after a TRUNCATE gives ORA-01466.
#
#   ./run.sh up | setup | truncate | extents | online | partition | shrink | evidence | all | sql | down | destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-object-no-longer-exists-lab
export LAB_PORT="${LAB_PORT:-1521}"
UPW=User_Passw0rd1
ROWS=50000

die() { echo "!! FAIL: $*" >&2; exit 1; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
pdb_sys() { { echo "alter session set container=FREEPDB1;"; echo "set heading off feedback on pages 0 lines 250"; cat; echo "exit"; } | run_sys; }
as_app() { { echo "set heading off feedback on pages 0 lines 250 serveroutput on"; cat; echo "exit"; } | docker exec -i "$C" sqlplus -s -L "app/$UPW@localhost:1521/FREEPDB1"; }
sig() { printf '%s\n' "$1" | grep -E "^$2=" | head -1 | cut -d= -f2- | tr -d '\r\n\t' | sed 's/ *$//'; }

wait_healthy() {
  for i in $(seq 1 90); do
    docker exec "$C" healthcheck.sh >/dev/null 2>&1 && return 0
    [ "$i" = 1 ] && echo "Waiting for the database to be ready..."
    sleep 5
  done
  die "timed out waiting for the database"
}

# --- tables -------------------------------------------------------------------------------------------------------
drop_all() { as_app >/dev/null <<'E'
begin
  for t in (select table_name from user_tables where table_name in ('T', 'F', 'P', 'X')) loop
    execute immediate 'drop table ' || t.table_name || ' purge';
  end loop;
end;
/
E
}
mkt() { # tablespace: table T, ROWS rows of 'x', direct-path load
  drop_all
  printf "create table t (id number, pad char(500)) tablespace %s;\ninsert /*+ append */ into t select level, 'x' from dual connect by level <= %s;\ncommit;\n" "$1" "$ROWS" | as_app >/dev/null
}
mkp() { # partitioned P in U64K (p1 = ids 1..ROWS/2, p2 = the rest) + an exchange table X with 10 'z' rows
  drop_all
  as_app >/dev/null <<E
create table p (id number, pad char(500)) tablespace u64k
  partition by range (id) (partition p1 values less than ($((ROWS / 2 + 1))), partition p2 values less than (maxvalue));
insert /*+ append */ into p select level, 'x' from dual connect by level <= $ROWS;
commit;
create table x tablespace u64k for exchange with table p;
insert into x select $((ROWS / 2)) + level, 'z' from dual connect by level <= 10;
commit;
E
}
warm() { echo "select count(*) from ${1:-t};" | as_app >/dev/null; }
reload_t() { printf "insert /*+ append */ into t select level, 'z' from dual connect by level <= %s;\ncommit;\n" "$ROWS"; }
fill() { # SQL that loads ROWS 'z' rows into a new table F in tablespace $1 (it takes the space the DDL freed)
  printf "create table f (id number, pad char(500)) tablespace %s;\ninsert /*+ append */ into f select level, 'z' from dual connect by level <= %s;\ncommit;\n" "$1" "$ROWS"
}

# --- the race -----------------------------------------------------------------------------------------------------
# race "<query>" "<DDL and loads>" : sets R_TAG (OK or the error), R_N rows read, R_X / R_Z 'x' and 'z' rows,
# R_D / R_C blocks read by direct path / through the cache, R_DDL any ORA- error from the DDL step.
race() {
  local out; out=$(mktemp)
  printf "delete sig;\ncommit;\n" | as_app >/dev/null
  printf "exec slow_read(q'[%s]', 100)\n" "$1" | as_app > "$out" 2>&1 &
  local pid=$! i
  for i in $(seq 1 150); do
    [ "$(echo "select 'P='||count(*) from v\$session where module = 'slow_read' and action = 'paused';" | pdb_sys | grep -o 'P=[0-9]*')" = "P=1" ] && break
    sleep 0.2
  done
  [ "$i" -lt 150 ] || { kill "$pid" 2>/dev/null; die "the reader never paused"; }
  R_DDL=$(printf '%s\n' "$2" | as_app 2>&1 | grep -o 'ORA-[0-9]*' | head -1 || true)
  printf "insert into sig values ('go');\ncommit;\n" | as_app >/dev/null
  wait "$pid" || true
  local line; line=$(grep -m1 '^READ=' "$out" || true)
  if [ -n "$line" ]; then
    IFS='|' read -r R_TAG R_N R_X R_Z R_D R_C <<< "${line#READ=}"
  else  # the error got past the procedure's exception handler
    R_TAG="RAISED $(grep -m1 -o 'ORA-[0-9]*: [^|]*' "$out" | grep -v ORA-06512 | head -1 || true)"; R_N=?; R_X=?; R_Z=?; R_D=?; R_C=?
  fi
  rm -f "$out"
}
show() { printf '   %-58s %s\n' "$1" "$(res)"; }
res() {
  case "$R_TAG" in
    OK) printf 'OK, %s rows (%s old, %s new)' "$R_N" "$R_X" "$R_Z" ;;
    ERR*) printf '%s after %s rows (%s new)' "${R_TAG#ERR }" "$R_N" "$R_Z" ;;
    *) printf '%s (escaped WHEN OTHERS)' "${R_TAG#RAISED }" ;;
  esac
  [ "$R_D" = "?" ] || { [ "$R_D" -gt 0 ] && printf ' [direct path]' || printf ' [buffer cache]'; }
  [ -z "${R_DDL:-}" ] || printf ' DDL: %s' "$R_DDL"
}
need_direct() { [ "$R_D" != "?" ] && [ "$R_D" -gt 0 ] || die "precondition: expected a direct-path read here (direct=$R_D cache=$R_C); this runner's memory may change Oracle's choice"; }
need_cache() { [ "$R_D" != "?" ] && [ "$R_D" = 0 ] && [ "$R_C" -gt 0 ] || die "precondition: expected a buffered read here (direct=$R_D cache=$R_C)"; }
expect_ok() { [ "$R_TAG" = OK ] && [ "$R_N" = "$1" ] && [ "$R_Z" = 0 ] || die "$2: expected OK with $1 old rows, got: $(res)"; }
expect_08103() { [[ "$R_TAG" == "ERR ORA-08103"* ]] && [ "$R_N" -lt "$ROWS" ] && [ "$R_Z" = 0 ] || die "$1: expected ORA-08103 part-way and no new rows, got: $(res)"; }

# --- drills -------------------------------------------------------------------------------------------------------
cmd_up() { docker compose up -d; wait_healthy; echo "Database is ready."; }

cmd_setup() {
  wait_healthy
  echo ">> FREEPDB1: tablespaces U64K, U1M, U8M (UNIFORM 64 KB / 1 MB / 8 MB extents), user APP, reader SLOW_READ."
  local out; out=$(run_sys < scripts/setup.sql) || { printf '%s\n' "$out"; die "setup.sql failed"; }
  printf '   %s, buffer cache %s MB; each test table: %s rows x CHAR(500), about 28 MB\n' "$(sig "$out" VERSION)" "$(sig "$out" CACHE_MB)" "$ROWS"
  echo ">> Setup complete."
}

cmd_truncate() {
  wait_healthy
  local nd nb
  echo ">> TRUNCATE while the reader is paused after 100 rows. 'First scan' = the first full scan after the load,"
  echo "   which Oracle reads by direct path; 'scanned before' = the table was read once, so it goes through the cache."
  mkt u64k; race "select pad from t" ""
  show "U64K | no DDL, first scan (control)"; need_direct; expect_ok "$ROWS" "control"
  mkt u64k; race "select pad from t" "truncate table t;"
  show "U64K | TRUNCATE, first scan"; need_direct; expect_08103 "direct-path reader after TRUNCATE (64 KB extents)"; nd=$R_N
  mkt u64k; warm; race "select pad from t" "truncate table t;"
  show "U64K | TRUNCATE, scanned before"; need_cache; expect_08103 "buffered reader after TRUNCATE"; nb=$R_N
  [ "$nb" -lt "$nd" ] || die "expected the buffered reader to fail sooner than the direct-path one ($nb vs $nd)"
  mkt u64k; warm; race "select pad from t" "truncate table t reuse storage;"
  show "U64K | TRUNCATE REUSE STORAGE, scanned before"; need_cache; expect_08103 "buffered reader after TRUNCATE REUSE STORAGE"
  mkt u1m; race "select pad from t" "truncate table t;"
  show "U1M  | TRUNCATE, first scan"; need_direct; expect_ok "$ROWS" "direct-path reader after TRUNCATE (1 MB extents)"
  echo "   ^ every row of a table that was already empty"
  echo ">> The same, but $ROWS new rows are loaded after the TRUNCATE, before the reader carries on:"
  mkt u1m; race "select pad from t" "truncate table t;
$(reload_t)"
  show "U1M  | TRUNCATE + reload, first scan"; need_direct; expect_08103 "direct-path reader after TRUNCATE + reload"
  mkt u64k; warm; race "select pad from t" "truncate table t;
$(reload_t)"
  show "U64K | TRUNCATE + reload, scanned before"; need_cache; expect_08103 "buffered reader after TRUNCATE + reload"
  mkt u64k; warm; race "select pad from t" "delete t;
commit;"
  show "U64K | control: DELETE + COMMIT, scanned before"; expect_ok "$ROWS" "DELETE control"
}

cmd_extents() {
  wait_healthy
  echo ">> Buffered reader, TRUNCATE, same table in three UNIFORM tablespaces:"
  local ts n64="" n1m="" ext out
  for ts in u64k u1m u8m; do
    mkt "$ts"; warm
    out=$(echo "select 'EXT='||count(*) from user_extents where segment_name = 'T';" | as_app)
    ext=$(sig "$out" EXT)
    race "select pad from t" "truncate table t;"
    show "$(printf '%-4s (%s extents)' "$ts" "$ext")"; need_cache
    case $ts in
      u64k) expect_08103 "U64K"; n64=$R_N ;;
      u1m) expect_08103 "U1M"; n1m=$R_N ;;
      u8m) expect_ok "$ROWS" "U8M (few extents)" ;;
    esac
  done
  [ "$n64" -lt "$n1m" ] || die "expected the reader to get further with 1 MB extents than with 64 KB ($n64 vs $n1m)"
  echo "   (the reader fails when it reads the segment's extent map again; bigger extents, later failure)"
}

cmd_online() {
  wait_healthy
  echo ">> 'ONLINE' operations, buffered readers (U64K):"
  mkt u64k; warm; race "select pad from t" "alter table t move online;"
  show "full scan | ALTER TABLE MOVE ONLINE"; need_cache; expect_08103 "MOVE ONLINE"
  local q="select /*+ index(t t_i) */ pad from t where id > 0"
  mkidx() { mkt u64k; printf "create index t_i on t(id) tablespace u64k;\nselect /*+ index(t t_i) */ count(pad) from t where id > 0;\n" | as_app >/dev/null; }
  mkidx; race "$q" "alter index t_i rebuild online;"
  show "index range scan | REBUILD ONLINE"; expect_ok "$ROWS" "REBUILD ONLINE, no reuse"
  mkidx; race "$q" "alter index t_i rebuild online;
$(fill u64k)"
  show "index range scan | REBUILD ONLINE, then a load"; expect_08103 "REBUILD ONLINE + reuse"
  mkidx; race "$q" "alter index t_i coalesce;
$(fill u64k)"
  show "index range scan | COALESCE, then a load"; expect_ok "$ROWS" "COALESCE + load"
}

cmd_partition() {
  wait_healthy
  local half=$((ROWS / 2))
  echo ">> Partitioned table P (p1 = first $half ids, p2 = the rest), reader scans p1 then p2:"
  mkp; warm p; race "select pad from p" "alter table p truncate partition p2;"
  show "whole table | TRUNCATE PARTITION p2 (not reached yet)"; expect_08103 "truncate p2"
  [ "$R_N" -ge "$half" ] || die "expected all of p1 ($half rows) to be read before the failure, got $R_N"
  mkp; warm p; race "select pad from p" "alter table p drop partition p2;"
  show "whole table | DROP PARTITION p2"; expect_08103 "drop p2"
  mkp; warm p; race "select pad from p where id <= $half" "alter table p truncate partition p2;"
  show "pruned to p1 | TRUNCATE PARTITION p2"; expect_ok "$half" "pruned reader"
  mkp; warm p; race "select pad from p" "alter table p exchange partition p2 with table x;"
  show "whole table | EXCHANGE PARTITION p2 (X has 10 new rows)"; expect_ok "$ROWS" "exchange"
  mkp; warm p; race "select pad from p" "alter table p exchange partition p2 with table x;
truncate table x;
insert /*+ append */ into x select $half + level, 'z' from dual connect by level <= $half;
commit;"
  show "whole table | EXCHANGE, then reload the old p2 (now X)"; expect_08103 "exchange + reload"
}

cmd_shrink() {
  wait_healthy
  echo ">> SHRINK SPACE on a table with every second row deleted (U64K, row movement on), buffered reader:"
  local prep="delete t where mod(id, 2) = 0;
commit;
alter table t enable row movement;"
  mkt u64k; printf '%s\n' "$prep" | as_app >/dev/null; warm; race "select pad from t" "alter table t shrink space compact;"
  show "SHRINK SPACE COMPACT"; expect_ok "$((ROWS / 2))" "shrink compact"
  mkt u64k; printf '%s\n' "$prep" | as_app >/dev/null; warm; race "select pad from t" "alter table t shrink space;"
  show "SHRINK SPACE"
  [[ "$R_TAG" == "RAISED ORA-10632"* ]] || die "expected ORA-10632 raised past the reader's WHEN OTHERS, got: $(res)"
  echo ">> The same, with a minimal block whose handler is WHEN OTHERS THEN NULL:"
  mkt u64k; printf '%s\n' "$prep" | as_app >/dev/null; warm
  local out; out=$(mktemp)
  printf "delete sig;\ncommit;\n" | as_app >/dev/null
  as_app > "$out" 2>&1 <<'E' &
declare
  v varchar2(600); go pls_integer; n pls_integer := 0;
  cursor c is select pad from t;
begin
  dbms_application_info.set_module('slow_read', 'reading');
  open c;
  loop
    fetch c into v;
    exit when c%notfound;
    n := n + 1;
    if n = 100 then
      dbms_application_info.set_action('paused');
      loop select count(*) into go from sig; exit when go > 0; dbms_session.sleep(0.2); end loop;
    end if;
  end loop;
  close c;
  dbms_output.put_line('MIN=finished');
exception when others then null;
end;
/
E
  local pid=$! i
  for i in $(seq 1 150); do
    [ "$(echo "select 'P='||count(*) from v\$session where module = 'slow_read' and action = 'paused';" | pdb_sys | grep -o 'P=[0-9]*')" = "P=1" ] && break
    sleep 0.2
  done
  echo "alter table t shrink space;" | as_app >/dev/null
  printf "insert into sig values ('go');\ncommit;\n" | as_app >/dev/null
  wait "$pid" || true
  local got; got=$(grep -m1 -o 'ORA-10632: invalid ROWID' "$out" || true)
  printf '   %-58s %s\n' "WHEN OTHERS THEN NULL" "${got:-no error} reached the caller"
  rm -f "$out"
  [ -n "$got" ] || die "expected ORA-10632 to reach the caller past WHEN OTHERS THEN NULL"
}

cmd_evidence() {
  wait_healthy
  echo ">> What a failed reader leaves behind:"
  local out
  out=$(docker exec "$C" bash -c 'D=$(ls -d /opt/oracle/diag/rdbms/*/*/trace); echo "ALERT=$(grep -c "ORA-08103\|ORA-8103" $D/alert_*.log || true)"; f=$(ls -t $(grep -l "ORA-8103 objd mismatch" $D/*.trc 2>/dev/null) 2>/dev/null | head -1); echo "TRCS=$(grep -l "ORA-8103 objd mismatch" $D/*.trc 2>/dev/null | wc -l)"; echo "LINE=$(grep -m1 "objd mismatch" "$f" 2>/dev/null | sed "s/.*ORA-8103/ORA-8103/")"')
  printf '   alert log lines with ORA-08103: %s; trace files with an objd mismatch: %s\n' "$(sig "$out" ALERT)" "$(sig "$out" TRCS)"
  printf '   trace: %s\n' "$(sig "$out" LINE)"
  [ "$(sig "$out" ALERT)" = 0 ] || die "expected no ORA-08103 in the alert log"
  [ "$(sig "$out" TRCS)" -gt 0 ] || die "expected trace files with 'ORA-8103 objd mismatch' (run truncate first)"
  mkt u64k; warm; race "select pad from t" "truncate table t;"
  out=$(as_app 2>&1 <<'E'
analyze table t validate structure cascade;
select 'VALID=done' from dual;
E
)
  [ "$(sig "$out" VALID)" = done ] || die "VALIDATE STRUCTURE failed: $out"
  out=$(docker exec "$C" bash -c 'dbv file=/opt/oracle/oradata/FREE/FREEPDB1/u64k01.dbf 2>&1 | grep "Total Pages Marked Corrupt" | grep -o "[0-9]*$"')
  printf '   right after a reader failed: VALIDATE STRUCTURE CASCADE OK, DBVERIFY on u64k01.dbf: %s pages corrupt\n' "$out"
  [ "$out" = 0 ] || die "expected DBVERIFY to find no corrupt pages"
  echo ">> DATA_OBJECT_ID before and after each kind of DDL:"
  oid() { echo "select 'O='||data_object_id from user_objects where object_name = '$1' and nvl(subobject_name, '-') = '${2:--}';" | as_app | sig "$(cat)" O; }
  local a b
  mkt u64k; a=$(oid T); echo "truncate table t;" | as_app >/dev/null; b=$(oid T)
  printf '   TRUNCATE: %s -> %s\n' "$a" "$b"; [ "$a" != "$b" ] || die "expected TRUNCATE to change DATA_OBJECT_ID"
  mkt u64k; printf "delete t where mod(id, 2) = 0;\ncommit;\nalter table t enable row movement;\n" | as_app >/dev/null
  a=$(oid T); echo "alter table t shrink space;" | as_app >/dev/null; b=$(oid T)
  printf '   SHRINK SPACE: %s -> %s\n' "$a" "$b"; [ "$a" = "$b" ] || die "expected SHRINK SPACE to keep DATA_OBJECT_ID"
  mkp; a="$(oid P P2)/$(oid X)"; echo "alter table p exchange partition p2 with table x;" | as_app >/dev/null; b="$(oid P P2)/$(oid X)"
  printf '   EXCHANGE (p2/x): %s -> %s\n' "$a" "$b"; [ "$b" = "${a#*/}/${a%/*}" ] || die "expected EXCHANGE to swap the two DATA_OBJECT_IDs"
  mkt u64k
  out=$(as_app 2>&1 <<'E' || true
variable s number
exec :s := dbms_flashback.get_system_change_number
truncate table t;
select count(*) from t as of scn :s;
E
)
  printf '   SELECT ... AS OF SCN (before the TRUNCATE): %s\n' "$(printf '%s\n' "$out" | grep -m1 -o 'ORA-01466: [^.]*')"
  printf '%s\n' "$out" | grep -q 'ORA-01466' || die "expected ORA-01466 for AS OF across a TRUNCATE"
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  truncate) cmd_truncate ;;
  extents) cmd_extents ;;
  online) cmd_online ;;
  partition) cmd_partition ;;
  shrink) cmd_shrink ;;
  evidence) cmd_evidence ;;
  all) cmd_setup; cmd_truncate; cmd_extents; cmd_online; cmd_partition; cmd_shrink; cmd_evidence; drop_all; echo ">> All checks passed." ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,22p' "$0"; exit 1 ;;
esac
