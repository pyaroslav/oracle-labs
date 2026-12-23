#!/usr/bin/env bash
# Roles in PL/SQL lab — driver. Why a grant that works in SQL*Plus fails inside a procedure (ORA-00942, ORA-01031,
# ORA-41904, ORA-06565) on Oracle AI Database 26ai Free, and what each fix covers. Everything runs via `docker exec`,
# so you only need Docker. Companion to the post on roles inside PL/SQL.
#
#   SETUP   : HR owns EMP (2 rows). APP reads HR.EMP only through the role EMP_READER and has CREATE TABLE only through
#             DB_DEVELOPER_ROLE; CREATE SESSION / PROCEDURE / VIEW are direct grants. Every drill starts from this.
#   ROLES   : asserted: in SQL, APP reads HR.EMP (2 rows) and creates a table; SESSION_ROLES has rows in SQL and none
#             inside a definer's-rights procedure; a procedure with static SQL on HR.EMP compiles with errors
#             (ORA-00942); the same query as dynamic SQL compiles and fails when run (ORA-00942); CREATE TABLE through
#             EXECUTE IMMEDIATE in a procedure fails with ORA-01031; SET ROLE in a procedure: ORA-06565; a view on
#             HR.EMP: ORA-41904.
#   INVOKER : asserted: an AUTHID CURRENT_USER procedure reads HR.EMP when APP calls it; called from a definer's-rights
#             procedure, the same code fails (ORA-00942); a scheduler job running the invoker's-rights procedure
#             succeeds, a job running the definer's-rights wrapper fails with ORA-00942.
#   CBAC    : the role granted to the procedure itself (GRANT EMP_READER TO PROCEDURE ...). Asserted: dynamic SQL in
#             it now works; static SQL still doesn't compile (ORA-00942); DB_DEVELOPER_ROLE granted to the DDL
#             procedure makes its CREATE TABLE work.
#   DIRECT  : asserted: with SELECT ON HR.EMP granted directly to APP, the static procedure compiles and returns 2 and
#             the view is created; granting that view to APP2 fails (ORA-01720) until HR's grant has WITH GRANT
#             OPTION, then APP2 reads it; SELECT ANY TABLE ON SCHEMA HR through a role: the procedure still doesn't
#             compile (ORA-00942); granted directly: it does.
#
#   ./run.sh up         # start the container (first run pulls the image)
#   ./run.sh roles | invoker | cbac | direct
#   ./run.sh all        # every drill, under a minute
#   ./run.sh sql        # SQL*Plus as APP
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-definer-roles-lab
export LAB_PORT="${LAB_PORT:-1521}"
CS="localhost:1521/FREEPDB1"

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
pw()  { case "$1" in hr) echo Hr_Passw0rd1;; app) echo App_Passw0rd1;; app2) echo App2_Passw0rd1;; esac; }
# as <user|sys>: run SQL*Plus on stdin; output on stdout, never fails the script
as() {
  local who="$1"; shift
  if [ "$who" = sys ]; then { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "sys/Lab_Passw0rd1@$CS as sysdba" 2>&1 || true
  else { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$who/$(pw "$who")@$CS" 2>&1 || true; fi
}
val() { printf 'set heading off feedback off pages 0 lines 300 serveroutput on\n%s\n' "$2" | as "$1" | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | head -1; }
ora() { printf '%s\n' "$1" | grep -oE 'ORA-[0-9]{5}' | head -1 || true; }
sig() { printf '%s\n' "$1" | tr -d '\r' | grep -o "$2=[^ ]*" | head -1 | cut -d= -f2- || true; }
# expect_ora <code> <user> <sql>: run it, require that error first
expect_ora() { local o; o=$(printf '%s\n' "$3" | as "$2"); [ "$(ora "$o")" = "$1" ] || die "expected $1 from $2: $3 -> $o"; }
expect_ok()  { local o; o=$(printf '%s\n' "$2" | as "$1"); [ -z "$(ora "$o")" ] || die "expected success from $1: $2 -> $o"; }
# compile_errors <user> <procedure>: the first error code in USER_ERRORS, or "none"
compile_errors() {
  local e
  e=$(val "$1" "select nvl(max(regexp_substr(text, '(ORA|PLS)-[0-9]{5}')), 'none') from user_errors where name = upper('$2');")
  echo "${e:-none}"
}
# job_result <job>: run the job in its own session as its owner, wait for it, print STATUS:ERROR#
job_result() {
  expect_ok app "begin dbms_scheduler.create_job('$1', job_type => 'STORED_PROCEDURE', job_action => '$2', enabled => false); end;
/
exec dbms_scheduler.run_job('$1', use_current_session => false)"
  local r=""
  for _ in $(seq 1 30); do
    r=$(val app "select status || ':' || error# from user_scheduler_job_run_details where job_name = '$1' order by log_id desc fetch first 1 row only;")
    [ -n "$r" ] && break
    sleep 1
  done
  echo "$r"
}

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
  m=$(docker exec -i "$C" sqlplus -s -L "sys/Lab_Passw0rd1@$CS as sysdba" < scripts/setup.sql 2>&1)
  [ "$(sig "$m" USERS)" = 3 ] && [ "$(sig "$m" APP_ROLES)" = 2 ] && [ "$(sig "$m" APP_DIRECT_EMP)" = 0 ] \
    && [ "$(sig "$m" APP_DIRECT_CREATE_TABLE)" = 0 ] || die "setup: $m"
}

# the procedures every drill uses (created by APP)
make_procs() {
  as app <<'EOF' >/dev/null
create or replace procedure emp_static authid definer is n number;
begin select count(*) into n from hr.emp; dbms_output.put_line('static=' || n); end;
/
create or replace procedure emp_dynamic authid definer is n number;
begin execute immediate 'select count(*) from hr.emp' into n; dbms_output.put_line('dynamic=' || n); end;
/
create or replace procedure make_table authid definer is
begin execute immediate 'create table t_from_proc (x number)'; end;
/
create or replace procedure emp_invoker authid current_user is n number;
begin execute immediate 'select count(*) from hr.emp' into n; dbms_output.put_line('invoker=' || n); end;
/
create or replace procedure call_invoker authid definer is
begin emp_invoker; end;
/
create or replace procedure roles_inside authid definer is n number;
begin select count(*) into n from session_roles; dbms_output.put_line('roles_inside=' || n); end;
/
create or replace procedure set_role_inside authid definer is
begin execute immediate 'set role emp_reader'; end;
/
EOF
}

cmd_roles() {
  echo "== ROLES: the same privileges in SQL and inside a definer's-rights procedure"
  reset; make_procs
  [ "$(val app "select count(*) from hr.emp;")" = 2 ] || die "APP should read HR.EMP in SQL"
  expect_ok app "create table t_direct (x number);"
  ok "in SQL: APP reads HR.EMP (2 rows) through EMP_READER and creates a table through DB_DEVELOPER_ROLE"

  local sr pr
  sr=$(val app "select count(*) from session_roles;")
  pr=$(val app "exec roles_inside")
  [ "$sr" -ge 1 ] && [ "$pr" = "roles_inside=0" ] || die "session roles: SQL $sr, procedure $pr"
  ok "SESSION_ROLES: $sr row(s) in SQL, 0 inside a definer's-rights procedure"

  [ "$(compile_errors app emp_static)" = ORA-00942 ] || die "static procedure should not compile: $(compile_errors app emp_static)"
  [ "$(compile_errors app emp_dynamic)" = none ] || die "dynamic procedure should compile"
  expect_ora ORA-00942 app "exec emp_dynamic"
  ok "static SQL on HR.EMP: compiles with errors (ORA-00942); the same query as dynamic SQL compiles, fails when run (ORA-00942)"

  local o
  o=$(echo "exec make_table" | as app)
  [ "$(ora "$o")" = ORA-01031 ] || die "make_table: $o"
  expect_ora ORA-06565 app "exec set_role_inside"
  o=$(echo "create view emp_v as select id, name from hr.emp;" | as app)
  [ "$(ora "$o")" = ORA-41904 ] && grep -q 'Missing object privilege on "HR"."EMP" to create a view' <<<"$o" || die "view: $o"
  ok "CREATE TABLE through EXECUTE IMMEDIATE: ORA-01031; SET ROLE in a procedure: ORA-06565; a view on HR.EMP: ORA-41904"
}

cmd_invoker() {
  echo "== INVOKER: AUTHID CURRENT_USER, and who calls it"
  reset; make_procs
  [ "$(val app "exec emp_invoker")" = "invoker=2" ] || die "invoker's-rights procedure called by APP"
  ok "AUTHID CURRENT_USER, called by APP: reads 2 rows (APP's roles are on)"
  expect_ora ORA-00942 app "exec call_invoker"
  ok "the same procedure called from a definer's-rights procedure: ORA-00942 (no roles for the whole call)"
  local j1 j2
  j1=$(job_result J_INVOKER EMP_INVOKER)
  j2=$(job_result J_WRAPPER CALL_INVOKER)
  [ "$j1" = "SUCCEEDED:0" ] && [ "$j2" = "FAILED:942" ] || die "jobs: invoker $j1, wrapper $j2"
  ok "scheduler job running the invoker's-rights procedure: SUCCEEDED; job running the definer's-rights wrapper: FAILED, ORA-00942"
}

cmd_cbac() {
  echo "== CBAC: the role granted to the procedure"
  reset; make_procs
  expect_ok sys "grant emp_reader to procedure app.emp_dynamic;
grant emp_reader to procedure app.emp_static;
grant db_developer_role to procedure app.make_table;"
  [ "$(val app "exec emp_dynamic")" = "dynamic=2" ] || die "dynamic SQL with the role on the procedure"
  ok "GRANT EMP_READER TO PROCEDURE emp_dynamic: dynamic SQL returns 2"
  expect_ok app "alter procedure emp_static compile;"
  [ "$(compile_errors app emp_static)" = ORA-00942 ] || die "static SQL should still not compile"
  ok "GRANT EMP_READER TO PROCEDURE emp_static: static SQL still doesn't compile (ORA-00942)"
  expect_ok app "exec make_table"
  [ "$(val app "select count(*) from user_tables where table_name = 'T_FROM_PROC';")" = 1 ] || die "make_table"
  ok "GRANT DB_DEVELOPER_ROLE TO PROCEDURE make_table: its CREATE TABLE works"
}

cmd_direct() {
  echo "== DIRECT: grants made to APP itself"
  reset; make_procs
  expect_ok sys "grant select on hr.emp to app;"
  expect_ok app "alter procedure emp_static compile;"
  [ "$(compile_errors app emp_static)" = none ] && [ "$(val app "exec emp_static")" = "static=2" ] || die "static after direct grant"
  expect_ok app "create view emp_v as select id, name from hr.emp;"
  ok "SELECT ON HR.EMP granted to APP: the static procedure compiles and returns 2; the view is created"
  expect_ora ORA-01720 app "grant select on emp_v to app2;"
  expect_ok sys "grant select on hr.emp to app with grant option;"
  expect_ok app "grant select on emp_v to app2;"
  [ "$(val app2 "select count(*) from app.emp_v;")" = 2 ] || die "APP2 through the view"
  ok "granting the view to APP2: ORA-01720; after WITH GRANT OPTION on HR's grant, APP2 reads 2 rows"

  expect_ok sys "revoke select on hr.emp from app;
create role hr_schema_reader;
grant select any table on schema hr to hr_schema_reader;
grant hr_schema_reader to app;"
  expect_ok app "alter procedure emp_static compile;"
  [ "$(compile_errors app emp_static)" = ORA-00942 ] || die "schema privilege through a role should not help"
  expect_ok sys "grant select any table on schema hr to app;"
  expect_ok app "alter procedure emp_static compile;"
  [ "$(compile_errors app emp_static)" = none ] || die "direct schema privilege should help"
  expect_ok sys "drop role hr_schema_reader;"
  ok "SELECT ANY TABLE ON SCHEMA HR through a role: still ORA-00942; granted directly to APP: compiles"
}

cmd_all() {
  local t=$SECONDS
  cmd_roles; cmd_invoker; cmd_cbac; cmd_direct
  echo "== ALL DRILLS PASSED ($(( SECONDS - t )) s)"
}

case "${1:-}" in
  up) docker compose up -d; wait_healthy ;;
  roles|invoker|cbac|direct) wait_healthy >/dev/null; "cmd_$1" ;;
  all) wait_healthy; cmd_all ;;
  sql) docker exec -it "$C" sqlplus -L "app/App_Passw0rd1@$CS" ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,28p' "$0"; exit 1 ;;
esac
