#!/usr/bin/env bash
# Oracle ORA-01950 lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need Docker.
# Companion to the post on ORA-01950 (26ai: "The user X has insufficient quota on tablespace Y"; 21c and older:
# "no privileges on tablespace").
#
#   NOQUOTA   : DB_DEVELOPER_ROLE (or CONNECT+RESOURCE) and no quota. CREATE TABLE and CREATE INDEX succeed with no
#               segment; the first INSERT fails with ORA-01950, even when SYS runs it (the message names the owner).
#   TAKEAWAY  : QUOTA 0 on a user who has data. The user vanishes from DBA_TS_QUOTAS, reads and in-place updates still
#               work, and the next extent fails with ORA-01536 (not 01950), for SYS too, and for an index rebuild.
#   EARLY     : a 2 MB quota fails with about 1.1 MB used (the next extent is 1 MB). The failed INSERT keeps its extents
#               with 0 rows in them. A dropped table in the recycle bin is purged without notice to make room.
#   PARTITION : interval partitions STORE IN a tablespace with no quota: inserts work until the first row of a new
#               month, which fails with ORA-01950.
#   IMPORT    : schema-mode impdp into a pre-created user copies the source's quota. include=TABLE or tables= without
#               quota creates empty tables and skips the rows. With a quota that is too small, the job is SUSPENDED (resumable,
#               2 hours) and the import log says nothing.
#   UNLIMITED : UNLIMITED TABLESPACE can't go into a role (ORA-01931), and once granted it reaches SYSTEM too.
#
#   ./run.sh up | setup | noquota | takeaway | early | partition | import | unlimited | all | sql | down | destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-tablespace-quota-lab
export LAB_PORT="${LAB_PORT:-1521}"
PW=Lab_Passw0rd1
UPW=User_Passw0rd1

die() { echo "!! FAIL: $*" >&2; exit 1; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }
pdb_sys() { { echo "alter session set container=FREEPDB1;"; echo "set heading off feedback on pages 0 lines 200"; cat; echo "exit"; } | run_sys; }
as_user() { { echo "set heading off feedback on pages 0 lines 200"; cat; echo "exit"; } | docker exec -i "$C" sqlplus -s -L "$1/$UPW@localhost:1521/FREEPDB1"; }
sig() { printf '%s\n' "$1" | grep -E "^$2=" | head -1 | cut -d= -f2- | tr -d '\r\n\t' | sed 's/ *$//'; }
# first error line for an ORA code, joined across SQL*Plus line wraps
ora() { printf '%s\n' "$1" | tr '\n' ' ' | sed 's/  */ /g' | grep -o "$2: .*" | head -1 | sed 's/ Help: .*//; s/ ORA-[0-9][0-9][0-9][0-9][0-9].*//; s/ $//' || true; }
quota_rows() { printf "select 'Q='||username||'|'||tablespace_name||'|'||bytes||'|'||max_bytes from dba_ts_quotas where username = '%s' order by tablespace_name;\n" "$1" | pdb_sys | grep '^Q=' | cut -d= -f2- || true; }
mkuser() { # name, extra clause for CREATE USER, role list
  printf "create user %s identified by %s default tablespace data %s;\ngrant %s to %s;\n" "$1" "$UPW" "$2" "$3" "$1" | pdb_sys > /dev/null
}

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
  echo ">> FREEPDB1: tablespaces DATA (300 MB) and HIST (100 MB), AUTOEXTEND OFF, so only quota ever stops a drill."
  local out; out=$(run_sys < scripts/setup.sql) || { printf '%s\n' "$out"; die "setup.sql failed"; }
  printf '   %s, deferred_segment_creation = %s\n' "$(sig "$out" VERSION)" "$(sig "$out" DEFERRED)"
  [ "$(sig "$out" DEFERRED)" = "TRUE" ] || die "expected deferred_segment_creation = TRUE (the default)"
  echo ">> Setup complete."
}

cmd_noquota() {
  wait_healthy
  echo ">> What the developer roles contain (any privilege with TABLESPACE in its name):"
  local out; out=$(pdb_sys <<'E'
select 'ROLEPRIVS='||count(*) from role_sys_privs where role in ('DB_DEVELOPER_ROLE','RESOURCE','CONNECT') and privilege like '%TABLESPACE%';
E
)
  printf '   DB_DEVELOPER_ROLE, RESOURCE, CONNECT: %s\n' "$(sig "$out" ROLEPRIVS)"
  [ "$(sig "$out" ROLEPRIVS)" = "0" ] || die "expected no tablespace privilege in the developer roles"
  mkuser dev "" db_developer_role
  mkuser res "" "connect, resource"
  echo ">> User DEV (DB_DEVELOPER_ROLE, default tablespace DATA, no quota): create a table and an index, then insert:"
  out=$(as_user dev 2>&1 <<'E' || true
create table orders (id number, pad varchar2(200));
create index orders_i on orders(id);
select 'SEG='||t.segment_created||'|'||i.segment_created from user_tables t, user_indexes i where t.table_name = 'ORDERS' and i.index_name = 'ORDERS_I';
insert into orders values (1, 'first row');
E
)
  printf '   CREATE TABLE: %s   CREATE INDEX: %s   segment created (table|index): %s\n' \
    "$(printf '%s\n' "$out" | grep -q 'Table created' && echo OK)" "$(printf '%s\n' "$out" | grep -q 'Index created' && echo OK)" "$(sig "$out" SEG)"
  printf '   first INSERT: %s\n' "$(ora "$out" ORA-01950)"
  [ "$(sig "$out" SEG)" = "NO|NO" ] || die "expected the table and index to exist with no segment"
  printf '%s' "$(ora "$out" ORA-01950)" | grep -q "The user DEV has insufficient quota on tablespace DATA" || die "expected ORA-01950 on the first insert"
  out=$(as_user dev 2>&1 <<'E' || true
create table now_t (id number) segment creation immediate;
create table ctas_t as select level id from dual connect by level <= 10;
create table empty_ctas as select 1 id from dual where 1 = 0;
create global temporary table gtt (id number) on commit preserve rows;
insert into gtt select level from dual connect by level <= 1000;
select 'EMPTY='||segment_created from user_tables where table_name = 'EMPTY_CTAS';
E
)
  printf '   SEGMENT CREATION IMMEDIATE and CTAS with rows: %s ORA-01950 at once\n' "$(printf '%s\n' "$out" | grep -c 'ORA-01950')"
  printf '   CTAS with no rows: %s; global temporary table + 1,000 rows: %s\n' \
    "$(printf '%s\n' "$out" | grep -q 'Table created' && echo created), segment created = $(sig "$out" EMPTY)" "$(printf '%s\n' "$out" | grep -o '1000 rows created')"
  [ "$(sig "$out" EMPTY)" = "NO" ] || die "expected the empty CTAS to be created with no segment"
  [ "$(printf '%s\n' "$out" | grep -c 'ORA-01950')" = "2" ] || die "expected ORA-01950 for SEGMENT CREATION IMMEDIATE and for the CTAS with rows"
  printf '%s\n' "$out" | grep -q '1000 rows created' || die "expected the global temporary table to need no quota"
  echo ">> The same as SYS, into DEV's table:"
  out=$(echo "insert into dev.orders values (1, 'from sys');" | pdb_sys 2>&1 || true)
  printf '   %s\n' "$(ora "$out" ORA-01950)"
  printf '%s' "$(ora "$out" ORA-01950)" | grep -q "The user DEV has" || die "expected SYS to get ORA-01950 naming DEV"
  echo ">> User RES (CONNECT + RESOURCE), the classic grant:"
  out=$(printf "create table r (id number);\ninsert into r values (1);\n" | as_user res 2>&1 || true)
  printf '   CREATE TABLE: %s   first INSERT: %s\n' "$(printf '%s\n' "$out" | grep -q 'Table created' && echo OK)" "$(ora "$out" ORA-01950)"
  [ -n "$(ora "$out" ORA-01950)" ] || die "expected ORA-01950 for RES"
  echo ">> The fix: a quota on the tablespace."
  echo "alter user dev quota 50m on data;" | pdb_sys > /dev/null
  out=$(echo "insert into orders select level, rpad('x', 200, 'x') from dual connect by level <= 1000;" | as_user dev 2>&1 || true)
  printf '   after QUOTA 50M ON DATA: %s; DBA_TS_QUOTAS: %s\n' "$(printf '%s\n' "$out" | grep -o '1000 rows created')" "$(quota_rows DEV)"
  printf '%s\n' "$out" | grep -q '1000 rows created' || die "expected the insert to work with a quota"
}

cmd_takeaway() {
  wait_healthy
  echo ">> User APP with QUOTA UNLIMITED ON DATA and a 5,000-row table; then ALTER USER APP QUOTA 0 ON DATA:"
  mkuser app "quota unlimited on data" db_developer_role
  printf "create table orders as select level id, rpad('x', 200, 'x') pad from dual connect by level <= 5000;\ncreate index orders_i on orders(id);\n" | as_user app > /dev/null
  printf '   DBA_TS_QUOTAS before: %s\n' "$(quota_rows APP)"
  echo "alter user app quota 0 on data;" | pdb_sys > /dev/null
  local q; q=$(quota_rows APP)
  local out; out=$(pdb_sys <<'E'
select 'TSQ='||q.blocks*8192||'|'||q.maxblocks from sys.tsq$ q join sys.user$ u on u.user# = q.user# join sys.ts$ t on t.ts# = q.ts# where u.name = 'APP' and t.name = 'DATA';
E
)
  printf '   DBA_TS_QUOTAS after: %s   SYS.TSQ$ (bytes used|max blocks): %s\n' "${q:-no row}" "$(sig "$out" TSQ)"
  [ -z "$q" ] || die "expected APP to disappear from DBA_TS_QUOTAS with QUOTA 0"
  out=$(as_user app 2>&1 <<'E' || true
select 'ROWS='||count(*) from orders;
update orders set pad = rpad('u', 200, 'u') where id <= 1000;
commit;
insert into orders values (5001, 'one more row');
commit;
insert into orders select 5001 + level, rpad('z', 200, 'z') from dual connect by level <= 20000;
E
)
  printf '   SELECT: %s rows   UPDATE: %s   1-row INSERT: %s\n' "$(sig "$out" ROWS)" "$(printf '%s\n' "$out" | grep -o '1000 rows updated')" "$(printf '%s\n' "$out" | grep -o '1 row created')"
  printf '   20,000-row INSERT: %s\n' "$(ora "$out" ORA-01536)"
  [ "$(sig "$out" ROWS)" = "5000" ] || die "expected the rows to stay readable"
  printf '%s\n' "$out" | grep -q '1000 rows updated' || die "expected the in-place update to work"
  printf '%s\n' "$out" | grep -q '1 row created' || die "expected a 1-row insert to fit in the existing extents"
  [ -n "$(ora "$out" ORA-01536)" ] || die "expected ORA-01536 once a new extent is needed"
  echo ">> The same 20,000 rows as SYS, and an index rebuild as SYS:"
  out=$(pdb_sys 2>&1 <<'E' || true
insert into app.orders select 100000 + level, rpad('s', 200, 's') from dual connect by level <= 20000;
rollback;
alter index app.orders_i rebuild;
E
)
  printf '   SYS INSERT: %s\n' "$(ora "$out" ORA-01536)"
  printf '   ALTER INDEX ... REBUILD: %s\n' "$(printf '%s\n' "$out" | grep -c 'ORA-01536' | sed 's/^2$/ORA-01536 too/')"
  [ "$(printf '%s\n' "$out" | grep -c 'ORA-01536')" = "2" ] || die "expected ORA-01536 for SYS and for the rebuild"
  echo ">> A new user created with QUOTA 0 ON DATA (never had space):"
  mkuser fresh "quota 0 on data" db_developer_role
  out=$(printf "create table t (id number);\ninsert into t values (1);\n" | as_user fresh 2>&1 || true)
  printf '   first INSERT: %s\n' "$(ora "$out" ORA-01536)"
  q=$(quota_rows FRESH); printf '   DBA_TS_QUOTAS: %s\n' "${q:-no row}"
  [ -z "$q" ] || die "expected no DBA_TS_QUOTAS row for a QUOTA 0 user"
  [ -n "$(ora "$out" ORA-01536)" ] || die "expected ORA-01536 (not 01950) for a user with an explicit QUOTA 0"
}

cmd_early() {
  wait_healthy
  echo ">> User EXT with QUOTA 2M ON DATA; table T with an index, one INSERT of 20,000 rows (about 4 MB):"
  mkuser ext "quota 2m on data" db_developer_role
  local out; out=$(as_user ext 2>&1 <<'E' || true
create table t (id number, pad varchar2(200));
create index t_i on t(id);
insert into t select level, rpad('x', 200, 'x') from dual connect by level <= 20000;
select 'ROWS='||count(*) from t;
select 'SEG='||bytes||'|'||extents from user_segments where segment_name = 'T';
select 'EXT='||listagg(bytes/1024, ',') within group (order by extent_id) from user_extents where segment_name = 'T' and extent_id >= 14;
E
)
  local seg; seg=$(sig "$out" SEG || true)
  printf '   %s\n' "$(ora "$out" ORA-01536)"
  local q; q=$(quota_rows EXT)
  printf '   rows in T: %s; T still holds %s bytes in %s extents (the last ones, KB: %s)\n' \
    "$(sig "$out" ROWS)" "${seg%%|*}" "${seg##*|}" "$(sig "$out" EXT)"
  printf '   DBA_TS_QUOTAS (user|ts|bytes|max): %s, so the next 1 MB extent of T did not fit\n' "$q"
  [ "$(sig "$out" ROWS)" = "0" ] || die "expected the failed insert to leave 0 rows"
  local used; used=$(cut -d'|' -f3 <<<"$q")
  [ "$used" -lt 2097152 ] && [ $((2097152 - used)) -lt 1048576 ] || die "expected the failure with less than 1 MB of quota left but some left"
  echo ">> The same INSERT again (a retry):"
  out=$(echo "insert into t select level, rpad('x', 200, 'x') from dual connect by level <= 20000;" | as_user ext 2>&1 || true)
  local q2; q2=$(quota_rows EXT)
  printf '   %s; DBA_TS_QUOTAS bytes: %s (before the retry: %s)\n' "$(ora "$out" ORA-01536 | cut -c1-9)" "$(cut -d'|' -f3 <<<"$q2")" "$used"
  [ "$(cut -d'|' -f3 <<<"$q2")" = "$used" ] || die "expected the retry to allocate nothing more"
  echo ">> DROP TABLE T (it goes to the recycle bin), then a new table of about 2 MB:"
  out=$(as_user ext 2>&1 <<'E' || true
drop table t;
select 'BIN='||listagg(original_name, ',') within group (order by original_name) from user_recyclebin;
create table t2 as select level id, rpad('y', 200, 'y') pad from dual connect by level <= 8000;
select 'BIN2='||nvl(listagg(original_name, ',') within group (order by original_name), 'empty') from user_recyclebin;
flashback table t to before drop;
E
)
  printf '   recycle bin before: %s; CREATE TABLE T2: %s; recycle bin after: %s\n' \
    "$(sig "$out" BIN)" "$(printf '%s\n' "$out" | grep -q 'Table created' && echo OK)" "$(sig "$out" BIN2)"
  printf '   FLASHBACK TABLE T TO BEFORE DROP: %s\n' "$(printf '%s\n' "$out" | tr '\n' ' ' | grep -o 'ORA-[0-9]*: .*' | head -1 | sed 's/ Help: .*//; s/ $//')"
  [ "$(sig "$out" BIN2)" = "empty" ] || die "expected the recycle bin to be purged to make room"
  printf '%s\n' "$out" | grep -q 'ORA-38305' || die "expected FLASHBACK TABLE to fail with ORA-38305"
}

cmd_partition() {
  wait_healthy
  echo ">> User SALES: QUOTA UNLIMITED ON DATA only. Monthly interval partitions, first one in DATA, new ones STORE IN (HIST):"
  mkuser sales "quota unlimited on data" db_developer_role
  local out; out=$(as_user sales 2>&1 <<'E' || true
create table orders (id number, order_date date, pad varchar2(100))
  partition by range (order_date) interval (numtoyminterval(1, 'MONTH')) store in (hist)
  (partition p_2026_11 values less than (date '2026-12-01') tablespace data);
insert into orders select level, date '2026-11-01' + mod(level, 30), 'november' from dual connect by level <= 3000;
commit;
insert into orders values (3001, date '2026-12-01', 'first order of december');
select 'PARTS='||count(*) from user_tab_partitions where table_name = 'ORDERS';
E
)
  printf '   November (DATA): %s   first row of December: %s\n' "$(printf '%s\n' "$out" | grep -o '3000 rows created')" "$(ora "$out" ORA-01950)"
  printf '   partitions now: %s\n' "$(sig "$out" PARTS)"
  printf '%s' "$(ora "$out" ORA-01950)" | grep -q "tablespace HIST" || die "expected ORA-01950 on HIST for the first new partition"
  [ "$(sig "$out" PARTS)" = "1" ] || die "expected no new partition to be created"
}

impdp_run() { # logfile, extra args...
  local log=$1; shift
  docker exec "$C" bash -c "timeout 600 impdp system/$PW@localhost:1521/FREEPDB1 directory=lab_dp dumpfile=src.dmp logfile=$log $* 2>&1; echo IMPDP_RC=\$?"
}

cmd_import() {
  wait_healthy
  echo ">> User SRC (QUOTA UNLIMITED ON DATA): ORDERS (30,000 rows, about 8 MB) and CUSTOMERS; schema-mode expdp:"
  mkuser src "quota unlimited on data" db_developer_role
  printf "create table orders as select level id, rpad('x', 200, 'x') pad from dual connect by level <= 30000;\ncreate table customers as select level id, 'c'||level name from dual connect by level <= 100;\ncreate index orders_i on orders(id);\n" | as_user src > /dev/null
  docker exec "$C" bash -c "timeout 600 expdp system/$PW@localhost:1521/FREEPDB1 schemas=src directory=lab_dp dumpfile=src.dmp logfile=src_exp.log reuse_dumpfiles=y > /dev/null 2>&1" || die "expdp failed"
  local s; s=$(docker exec "$C" grep -c 'TABLESPACE_QUOTA' /tmp/src_exp.log || true)
  printf '   exported; the export log lists TABLESPACE_QUOTA: %s\n' "$([ "$s" -gt 0 ] && echo yes || echo no)"

  echo ">> 1. Pre-created IMP1 (no quota), schema-mode impdp remap_schema=src:imp1:"
  mkuser imp1 "" db_developer_role
  local out; out=$(impdp_run imp1.log remap_schema=src:imp1)
  printf '   %s\n' "$(printf '%s\n' "$out" | grep -E '^Job ' | sed 's/ at .*//')"
  printf '   rows in IMP1.ORDERS: %s   DBA_TS_QUOTAS for IMP1 now: %s\n' \
    "$(echo "select 'N='||count(*) from imp1.orders;" | pdb_sys | grep '^N=' | cut -d= -f2)" "$(quota_rows IMP1)"
  quota_rows IMP1 | grep -q '|-1$' || die "expected the import to copy SRC's unlimited quota to IMP1"

  echo ">> 2. Pre-created IMP2 (no quota), include=TABLE (what you get when you import tables, not the schema):"
  mkuser imp2 "" db_developer_role
  out=$(impdp_run imp2.log remap_schema=src:imp2 include=TABLE)
  printf '%s\n' "$out" | grep -E 'ORA-31693|ORA-01950' | head -3 | sed 's/^/   /'
  printf '   %s; impdp exit code %s\n' "$(printf '%s\n' "$out" | grep -E '^Job ' | sed 's/ at .*//')" "$(sig "$out" IMPDP_RC)"
  [ "$(sig "$out" IMPDP_RC)" = "5" ] || die "expected impdp exit code 5 (completed with errors)"
  out=$(echo "select 'T='||count(*) from dba_tables where owner = 'IMP2';
select 'I='||count(*) from dba_indexes where owner = 'IMP2';
select 'N='||count(*) from imp2.orders;" | pdb_sys)
  printf '   IMP2 has %s tables and %s index(es); rows in IMP2.ORDERS: %s\n' "$(sig "$out" T)" "$(sig "$out" I)" "$(sig "$out" N)"
  [ "$(sig "$out" T)" = "2" ] && [ "$(sig "$out" N)" = "0" ] || die "expected empty tables in IMP2"
  echo ">> 2b. Pre-created IMP4 (no quota), table mode: tables=src.orders remap_schema=src:imp4:"
  mkuser imp4 "" db_developer_role
  out=$(impdp_run imp4.log tables=src.orders remap_schema=src:imp4)
  printf '   %s; impdp exit code %s; rows in IMP4.ORDERS: %s; DBA_TS_QUOTAS for IMP4: %s\n' \
    "$(printf '%s\n' "$out" | grep -E '^Job ' | sed 's/ at .*//')" "$(sig "$out" IMPDP_RC)" \
    "$(echo "select 'N='||count(*) from imp4.orders;" | pdb_sys | grep '^N=' | cut -d= -f2)" "$(q=$(quota_rows IMP4); echo "${q:-no row}")"
  printf '%s\n' "$out" | grep -q 'ORA-01950' || die "expected a table-mode import to fail the data load with ORA-01950"
  [ "$(sig "$out" IMPDP_RC)" = "5" ] || die "expected impdp exit code 5 (completed with errors)"

  echo ">> 3. Pre-created IMP3 with QUOTA 1M ON DATA, include=TABLE, running in the background:"
  mkuser imp3 "quota 1m on data" db_developer_role
  local tmp; tmp=$(mktemp)
  impdp_run imp3.log remap_schema=src:imp3 include=TABLE > "$tmp" 2>&1 & local bg=$!
  local t0=$SECONDS st=""
  while [ $((SECONDS - t0)) -lt 120 ]; do
    out=$(echo "select 'R='||status||'|'||timeout||'|'||error_number from dba_resumable where status = 'SUSPENDED' and name like 'SYSTEM.SYS_IMPORT%';" | pdb_sys)
    st=$(sig "$out" R || true); [ -n "$st" ] && break
    sleep 3
  done
  printf '   DBA_RESUMABLE after %s s: status %s, timeout %s s, error ORA-0%s\n' $((SECONDS - t0)) "$(cut -d'|' -f1 <<<"$st")" "$(cut -d'|' -f2 <<<"$st")" "$(cut -d'|' -f3 <<<"$st")"
  [ "$(cut -d'|' -f3 <<<"$st")" = "1536" ] || { wait "$bg" || true; die "expected the import to be suspended on ORA-01536"; }
  sleep 20
  local nlog; nlog=$(docker exec "$C" bash -c "grep -ciE 'ORA-|suspend|resumable' /tmp/imp3.log || true")
  printf '   20 s later the import log has %s line(s) with ORA-, SUSPEND or RESUMABLE; the alert log: %s\n' \
    "$nlog" \
    "$(docker exec "$C" bash -c "grep -A1 'SYS_IMPORT.*suspended' /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log | tail -1 | sed 's/^FREEPDB1([0-9]*): *//'")"
  [ "$nlog" = "0" ] || { echo "alter user imp3 quota unlimited on data;" | pdb_sys > /dev/null; wait "$bg" || true; die "expected the import log to say nothing about the suspension"; }
  echo "   ALTER USER IMP3 QUOTA UNLIMITED ON DATA:"
  echo "alter user imp3 quota unlimited on data;" | pdb_sys > /dev/null
  wait "$bg" || true
  out=$(cat "$tmp"); rm -f "$tmp"
  printf '   %s, %s s after it started\n' "$(printf '%s\n' "$out" | grep -E '^Job ' | sed 's/ at .*//')" $((SECONDS - t0))
  printf '%s\n' "$out" | grep -q 'successfully completed' || die "expected the suspended import to finish once the quota was raised"
}

cmd_unlimited() {
  wait_healthy
  echo ">> UNLIMITED TABLESPACE:"
  local out; out=$(pdb_sys 2>&1 <<'E' || true
create role etl_role;
grant unlimited tablespace to etl_role;
drop role etl_role;
E
)
  printf '   GRANT ... TO a role: %s\n' "$(ora "$out" ORA-01931)"
  [ -n "$(ora "$out" ORA-01931)" ] || die "expected ORA-01931"
  mkuser etl "" db_developer_role
  out=$(printf "create table s (id number) tablespace system;\ninsert into s values (1);\n" | as_user etl 2>&1 || true)
  printf '   user ETL, table in SYSTEM, before the grant: %s\n' "$(ora "$out" ORA-01950)"
  printf '%s' "$(ora "$out" ORA-01950)" | grep -q "tablespace SYSTEM" || die "expected ORA-01950 on SYSTEM before the grant"
  echo "grant unlimited tablespace to etl;" | pdb_sys > /dev/null
  out=$(printf "insert into s values (1);\ncommit;\nselect 'TS='||tablespace_name from user_segments where segment_name = 'S';\n" | as_user etl 2>&1 || true)
  printf '   after GRANT UNLIMITED TABLESPACE TO ETL: %s, segment in %s; DBA_TS_QUOTAS for ETL: %s\n' \
    "$(printf '%s\n' "$out" | grep -o '1 row created')" "$(sig "$out" TS)" "$(q=$(quota_rows ETL); echo "${q:-no row}")"
  [ "$(sig "$out" TS)" = "SYSTEM" ] || die "expected UNLIMITED TABLESPACE to allow a segment in SYSTEM"
  [ -z "$(quota_rows ETL)" ] || die "expected no DBA_TS_QUOTAS row for a user with UNLIMITED TABLESPACE"
  out=$(pdb_sys <<'E'
select 'WHO='||listagg(p.grantee, ',') within group (order by p.grantee) from dba_sys_privs p join dba_users u on u.username = p.grantee where p.privilege = 'UNLIMITED TABLESPACE' and u.oracle_maintained = 'N';
E
)
  printf '   non-Oracle users with UNLIMITED TABLESPACE: %s\n' "$(sig "$out" WHO)"
  echo "revoke unlimited tablespace from etl;" | pdb_sys > /dev/null
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  noquota) cmd_noquota ;;
  takeaway) cmd_takeaway ;;
  early) cmd_early ;;
  partition) cmd_partition ;;
  import) cmd_import ;;
  unlimited) cmd_unlimited ;;
  all) cmd_setup; cmd_noquota; cmd_takeaway; cmd_early; cmd_partition; cmd_import; cmd_unlimited; echo ">> All checks passed." ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,19p' "$0"; exit 1 ;;
esac
