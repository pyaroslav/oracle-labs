#!/usr/bin/env bash
# Oracle schema privileges lab — driver. 26ai schema-level privileges (GRANT SELECT ANY TABLE ON SCHEMA HR TO APP)
# next to the per-object grants they replace, on Oracle AI Database 26ai Free. Everything runs via `docker exec`, so
# you only need Docker. Companion to the post on 26ai schema privileges.
#
#   SETUP    : HR owns EMPLOYEES and SALARIES. APP has SELECT ANY TABLE ON SCHEMA HR (granted by SYS), REPORTING has
#              SELECT on HR.EMPLOYEES (granted by HR), RO has READ ANY TABLE ON SCHEMA HR, RL has the role HR_READER
#              (SELECT ANY TABLE ON SCHEMA HR). Every drill starts from this state.
#   COVERAGE : asserted: a table HR creates later is readable by APP, not by REPORTING (ORA-00942); after HR swaps
#              EMPLOYEES for a new copy (CTAS + rename) REPORTING's grant stays on the old table and the new one is
#              ORA-00942 for it, while APP reads the new one; a materialized view is covered; a sequence and a function
#              aren't (ORA-41900, missing READ / EXECUTE) until SELECT ANY SEQUENCE / EXECUTE ANY PROCEDURE ON SCHEMA
#              HR are granted too; the grant is in DBA_SCHEMA_PRIVS only, not in DBA_SYS_PRIVS
#              or DBA_TAB_PRIVS; one table can't be revoked out of it (ORA-01927); no grant on SYS (ORA-41905).
#   LOCK     : asserted: SELECT ANY TABLE ON SCHEMA lets APP run SELECT ... FOR UPDATE on HR's rows, and HR's own update
#              of that row waits until APP ends its transaction; with READ ANY TABLE ON SCHEMA, RO reads but its
#              FOR UPDATE fails with ORA-41900.
#   GRANTS   : asserted: through the role, RL reads HR's tables in SQL but a definer's-rights procedure doesn't compile
#              (ORA-00942) and a view fails with ORA-41904; APP (direct grant) builds a view but can't grant it on
#              (ORA-01720) until its schema privilege has WITH ADMIN OPTION; APP can't grant the schema privilege
#              (ORA-01031); HR, with no DBA or GRANT ANY privilege, grants UPDATE ANY TABLE ON SCHEMA HR WITH ADMIN
#              OPTION to REPORTING and revokes the grant SYS made to APP.
#   REFRESH  : the schema refresh: export HR and the grantees, DROP USER HR CASCADE, import HR. Asserted: HR's dump has no
#              schema grants and APP's has one (SCHEMA_GRANT); the drop removes every schema grant on HR (users and
#              role); after the import REPORTING's per-object grant is back, APP and RL get ORA-00942; importing APP's
#              SCHEMA_GRANT before HR exists fails (ORA-25705); after HR, it works; the role's grant comes back only from
#              a script saved from DBA_SCHEMA_PRIVS before the drop.
#
#   ./run.sh up         # start the container (first run pulls the image)
#   ./run.sh coverage | lock | grants | refresh
#   ./run.sh all        # every drill, about two minutes
#   ./run.sh sql        # SQL*Plus as APP
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-schema-privs-lab
export LAB_PORT="${LAB_PORT:-1521}"
CS="localhost:1521/FREEPDB1"
SYSC="system/Lab_Passw0rd1@$CS"
HOLD=8

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
pw()  { case "$1" in hr) echo Hr_Passw0rd1;; app) echo App_Passw0rd1;; reporting) echo Rep_Passw0rd1;; ro) echo Ro_Passw0rd1;; rl) echo Rl_Passw0rd1;; esac; }
# as <user|sys>: run SQL*Plus on stdin; output on stdout, never fails the script
as() {
  local who="$1"; shift
  if [ "$who" = sys ]; then { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "sys/Lab_Passw0rd1@$CS as sysdba" 2>&1 || true
  else { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$who/$(pw "$who")@$CS" 2>&1 || true; fi
}
val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$2" | as "$1" | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | head -1; }
ora() { printf '%s\n' "$1" | grep -oE 'ORA-[0-9]{5}' | head -1 || true; }
sig() { printf '%s\n' "$1" | tr -d '\r' | grep -o "$2=[^ ]*" | head -1 | cut -d= -f2- || true; }
# expect_ora <code> <user> <sql>: run it, require that error
expect_ora() { local o; o=$(printf '%s\n' "$3" | as "$2"); [ "$(ora "$o")" = "$1" ] || die "expected $1 from $2: $3 -> $o"; }
expect_ok()  { local o; o=$(printf '%s\n' "$2" | as "$1"); [ -z "$(ora "$o")" ] || die "expected success from $1: $2 -> $o"; }
count_as() { val "$1" "select count(*) from $2;"; }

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
  docker exec "$C" bash -c 'mkdir -p /opt/oracle/oradata/dp && rm -f /opt/oracle/oradata/dp/*'
  m=$(docker exec -i "$C" sqlplus -s -L "sys/Lab_Passw0rd1@$CS as sysdba" < scripts/setup.sql 2>&1)
  [ "$(sig "$m" USERS)" = 5 ] && [ "$(sig "$m" SCHEMA_PRIVS)" = 3 ] || die "setup: $m"
  expect_ok hr "grant select on employees to reporting;"
}

cmd_coverage() {
  echo "== COVERAGE: APP has SELECT ANY TABLE ON SCHEMA HR; REPORTING has SELECT on HR.EMPLOYEES"
  reset
  [ "$(count_as app hr.employees)" = 2 ] && [ "$(count_as reporting hr.employees)" = 2 ] || die "baseline reads"
  as hr <<'EOF' >/dev/null
create table bonuses (emp_id number, amount number);
insert into bonuses values (1, 5);
commit;
EOF
  [ "$(count_as app hr.bonuses)" = 1 ] || die "APP should read a table created after the grant"
  expect_ora ORA-00942 reporting "select count(*) from hr.bonuses;"
  ok "HR creates BONUSES after the grants: APP reads it; REPORTING gets ORA-00942"

  as hr <<'EOF' >/dev/null
create table employees_new as select * from employees;
insert into employees_new values (3, 'cat', 'ops');
commit;
alter table employees rename to employees_old;
alter table employees_new rename to employees;
EOF
  [ "$(count_as app hr.employees)" = 3 ] || die "APP should read the new EMPLOYEES"
  expect_ora ORA-00942 reporting "select count(*) from hr.employees;"
  [ "$(count_as reporting hr.employees_old)" = 2 ] || die "REPORTING's grant should have stayed on the old table"
  ok "HR swaps EMPLOYEES (CTAS + rename): APP reads the new table (3 rows); REPORTING's grant stayed on EMPLOYEES_OLD, the new one is ORA-00942"

  as hr <<'EOF' >/dev/null
create materialized view emp_mv as select * from employees;
create sequence emp_seq;
create or replace function answer return number is begin return 42; end;
/
EOF
  [ "$(count_as app hr.emp_mv)" = 3 ] || die "APP should read the materialized view"
  local o
  o=$(echo "select hr.emp_seq.nextval from dual;" | as app)
  [ "$(ora "$o")" = ORA-41900 ] && grep -q 'missing READ privilege on "HR"."EMP_SEQ"' <<<"$o" || die "sequence: $o"
  o=$(echo "select hr.answer from dual;" | as app)
  [ "$(ora "$o")" = ORA-41900 ] && grep -q 'missing EXECUTE privilege on "HR"."ANSWER"' <<<"$o" || die "function: $o"
  ok "materialized view: covered; sequence: ORA-41900 missing READ; function: ORA-41900 missing EXECUTE"
  expect_ok sys "grant select any sequence on schema hr to app;
grant execute any procedure on schema hr to app;"
  [ "$(val app "select hr.emp_seq.nextval from dual;")" = 1 ] && [ "$(val app "select hr.answer from dual;")" = 42 ] || die "sequence/procedure schema privileges"
  expect_ok sys "revoke select any sequence on schema hr from app;
revoke execute any procedure on schema hr from app;"
  ok "...SELECT ANY SEQUENCE ON SCHEMA HR and EXECUTE ANY PROCEDURE ON SCHEMA HR: both work (two more grants)"

  [ "$(val sys "select count(*) from dba_schema_privs where grantee = 'APP';")" = 1 ] || die "DBA_SCHEMA_PRIVS"
  [ "$(val sys "select count(*) from dba_sys_privs where grantee = 'APP' and privilege like '%ANY TABLE%';")" = 0 ] || die "DBA_SYS_PRIVS"
  [ "$(val sys "select count(*) from dba_tab_privs where grantee = 'APP';")" = 0 ] || die "DBA_TAB_PRIVS"
  ok "APP's grant: 1 row in DBA_SCHEMA_PRIVS; 0 in DBA_SYS_PRIVS (ANY TABLE) and DBA_TAB_PRIVS"

  expect_ora ORA-01927 sys "revoke select on hr.salaries from app;"
  expect_ora ORA-41905 sys "grant select any table on schema sys to app;"
  ok "revoke one table (SALARIES) from APP: ORA-01927; a schema privilege on SYS: ORA-41905"
}

cmd_lock() {
  echo "== LOCK: SELECT ANY TABLE ON SCHEMA vs READ ANY TABLE ON SCHEMA"
  reset
  docker exec "$C" bash -c "printf 'select id from hr.employees where id = 1 for update;\nprompt LOCKED\nhost sleep $HOLD\nrollback;\nexit\n' > /tmp/lock.sql; rm -f /tmp/lock.out"
  docker exec -d "$C" bash -c "sqlplus -s -L app/App_Passw0rd1@$CS @/tmp/lock.sql > /tmp/lock.out 2>&1"
  for _ in $(seq 1 30); do docker exec "$C" grep -q LOCKED /tmp/lock.out 2>/dev/null && break; sleep 1; done
  docker exec "$C" grep -q LOCKED /tmp/lock.out || die "APP's FOR UPDATE didn't run: $(docker exec "$C" cat /tmp/lock.out)"
  local s e
  s=$(date +%s%N)
  expect_ok hr "update employees set name = 'ann2' where id = 1;
rollback;"
  e=$(( ($(date +%s%N) - s) / 1000000 ))
  [ "$e" -ge 3000 ] || die "HR's update should have waited for APP's lock (${e} ms)"
  ok "APP: SELECT ... FOR UPDATE on HR.EMPLOYEES row 1; HR's own UPDATE of that row waited ${e} ms, until APP rolled back"
  [ "$(count_as ro hr.employees)" = 2 ] || die "RO should read"
  local o
  o=$(echo "select id from hr.employees where id = 1 for update;" | as ro)
  [ "$(ora "$o")" = ORA-41900 ] && grep -q 'missing SELECT privilege' <<<"$o" || die "RO FOR UPDATE: $o"
  ok "RO (READ ANY TABLE ON SCHEMA): reads 2 rows; FOR UPDATE fails with ORA-41900 missing SELECT privilege"
}

cmd_grants() {
  echo "== GRANTS: roles, views, and who can grant"
  reset
  [ "$(count_as rl hr.employees)" = 2 ] || die "RL should read through the role"
  local o
  o=$(as rl <<'EOF'
create or replace procedure emp_count is n number; begin select count(*) into n from hr.employees; end;
/
show errors
EOF
)
  grep -q 'ORA-00942' <<<"$o" || die "RL procedure should not compile: $o"
  expect_ora ORA-41904 rl "create or replace view emp_v as select id, name from hr.employees;"
  ok "RL (via role HR_READER): SELECT works; a procedure doesn't compile (ORA-00942); a view: ORA-41904"

  expect_ok app "create or replace view emp_names as select id, name from hr.employees;"
  expect_ora ORA-01720 app "grant select on emp_names to reporting;"
  ok "APP (direct grant) builds view EMP_NAMES; granting it to REPORTING: ORA-01720"
  expect_ok sys "grant select any table on schema hr to app with admin option;"
  expect_ok app "grant select on emp_names to reporting;"
  ok "...with WITH ADMIN OPTION on APP's schema privilege, the grant works"
  expect_ok sys "revoke select any table on schema hr from app;
grant select any table on schema hr to app;"
  expect_ora ORA-01031 app "grant select any table on schema hr to ro;"
  ok "APP (no admin option) grants the schema privilege on: ORA-01031"

  [ "$(val sys "select count(*) from dba_sys_privs where grantee = 'HR' and privilege like 'GRANT ANY%';")" = 0 ] || die "HR has GRANT ANY"
  [ "$(val sys "select count(*) from dba_role_privs where grantee = 'HR';")" = 0 ] || die "HR has roles"
  expect_ok hr "grant update any table on schema hr to reporting with admin option;"
  [ "$(val sys "select admin_option from dba_schema_privs where grantee = 'REPORTING' and privilege = 'UPDATE ANY TABLE';")" = YES ] || die "HR's grant"
  expect_ok hr "revoke select any table on schema hr from app;"
  [ "$(val sys "select count(*) from dba_schema_privs where grantee = 'APP';")" = 0 ] || die "HR's revoke"
  expect_ora ORA-00942 app "select count(*) from hr.employees;"
  ok "HR (no roles, no GRANT ANY privilege) grants UPDATE ANY TABLE ON SCHEMA HR WITH ADMIN OPTION to REPORTING, and revokes SYS's grant to APP (APP: ORA-00942)"
}

dp() { docker exec "$C" bash -c "$1 $SYSC directory=lab_dp $2 2>&1" || true; }

cmd_refresh() {
  echo "== REFRESH: export HR and its grantees, DROP USER HR CASCADE, import HR"
  reset
  dp expdp "schemas=HR dumpfile=hr.dmp logfile=hr_exp.log" >/dev/null
  dp expdp "schemas=APP,RL dumpfile=grantees.dmp logfile=grantees_exp.log" >/dev/null
  dp impdp "dumpfile=hr.dmp sqlfile=hr.sql logfile=hr_sql.log" >/dev/null
  dp impdp "dumpfile=grantees.dmp sqlfile=grantees.sql logfile=grantees_sql.log" >/dev/null
  local nhr ngr
  nhr=$(docker exec "$C" grep -c 'ON SCHEMA' /opt/oracle/oradata/dp/hr.sql || true)
  ngr=$(docker exec "$C" grep -c 'ON SCHEMA "HR" TO "APP"' /opt/oracle/oradata/dp/grantees.sql || true)
  nall=$(docker exec "$C" grep -c 'ON SCHEMA' /opt/oracle/oradata/dp/grantees.sql || true)
  [ "$nhr" = 0 ] && [ "$ngr" = 1 ] && [ "$nall" = 1 ] || die "dump contents: HR $nhr, grantees $ngr of $nall"
  docker exec "$C" grep -q 'SCHEMA_EXPORT/SCHEMA_GRANT' /opt/oracle/oradata/dp/grantees_exp.log || die "no SCHEMA_GRANT in grantees export"
  ok "HR's dump: 0 schema grants; the grantees' dump (APP, RL): GRANT SELECT ANY TABLE ON SCHEMA \"HR\" TO \"APP\" (SCHEMA_GRANT); the role's grant is in neither"

  # what a careful DBA saves first
  as sys <<'EOF' >/dev/null
set heading off feedback off pages 0 lines 300 trimspool on
spool /opt/oracle/oradata/dp/schema_grants_hr.sql
select 'grant ' || privilege || ' on schema ' || schema || ' to ' || grantee ||
       case admin_option when 'YES' then ' with admin option' end || ';'
  from dba_schema_privs where schema = 'HR';
spool off
EOF
  [ "$(docker exec "$C" grep -c 'on schema HR' /opt/oracle/oradata/dp/schema_grants_hr.sql)" = 3 ] || die "saved script"

  expect_ok sys "drop user hr cascade;"
  [ "$(val sys "select count(*) from dba_schema_privs where schema = 'HR';")" = 0 ] || die "grants should be gone"
  ok "DROP USER HR CASCADE: DBA_SCHEMA_PRIVS on HR 3 -> 0 (APP, RO and the role HR_READER)"

  local o
  o=$(dp impdp "dumpfile=grantees.dmp include=SCHEMA_GRANT logfile=early.log")
  grep -q 'ORA-25705' <<<"$o" && grep -q 'completed with 1 error' <<<"$o" || die "early grant import: $o"
  ok "importing the grantees' SCHEMA_GRANT before HR exists: ORA-39083 / ORA-25705, job 'completed with 1 error(s)'"

  o=$(dp impdp "dumpfile=hr.dmp logfile=hr_imp.log")
  grep -q 'successfully completed' <<<"$o" || die "HR import: $o"
  [ "$(count_as reporting hr.employees)" = 2 ] || die "REPORTING's object grant should be back"
  expect_ora ORA-00942 app "select count(*) from hr.employees;"
  expect_ora ORA-00942 rl "select count(*) from hr.employees;"
  ok "impdp HR: successfully completed; REPORTING (per-object grant) reads 2 rows; APP and RL: ORA-00942"

  o=$(dp impdp "dumpfile=grantees.dmp include=SCHEMA_GRANT logfile=late.log")
  grep -q 'successfully completed' <<<"$o" || die "late grant import: $o"
  [ "$(count_as app hr.employees)" = 2 ] || die "APP should read again"
  expect_ora ORA-00942 rl "select count(*) from hr.employees;"
  ok "the grantees' SCHEMA_GRANT imported after HR: APP reads again; RL (role) still ORA-00942"

  as sys <<'EOF' >/dev/null
@/opt/oracle/oradata/dp/schema_grants_hr.sql
EOF
  [ "$(count_as rl hr.employees)" = 2 ] && [ "$(val sys "select count(*) from dba_schema_privs where schema = 'HR';")" = 3 ] || die "saved script replay"
  ok "the script saved from DBA_SCHEMA_PRIVS before the drop: all 3 grants back, RL reads again"
}

cmd_all() {
  local t=$SECONDS
  cmd_coverage; cmd_lock; cmd_grants; cmd_refresh
  echo "== ALL DRILLS PASSED ($(( SECONDS - t )) s)"
}

case "${1:-}" in
  up) docker compose up -d; wait_healthy ;;
  coverage|lock|grants|refresh) wait_healthy >/dev/null; "cmd_$1" ;;
  all) wait_healthy; cmd_all ;;
  sql) docker exec -it "$C" sqlplus -L "app/App_Passw0rd1@$CS" ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,32p' "$0"; exit 1 ;;
esac
