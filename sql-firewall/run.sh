#!/usr/bin/env bash
# Oracle SQL Firewall lab — driver. SQL Firewall (DBMS_SQL_FIREWALL) on Oracle AI Database 26ai Free.
# Everything runs via `docker exec` / `docker run`, so you only need Docker. "Another app server" is a short-lived
# client container from the same image, with its own hostname (appsrv2, appsrv3, ...) and IP, on the lab network.
# Companion to the post on 26ai SQL Firewall.
#
#   Every drill starts from PREPARE: a fresh APP schema (ORDERS, 1,000 rows; procedure MARK_PAID), a capture of a
#   "daytime" workload run by APP on the database host (lookups by id with literals, a status update, MARK_PAID),
#   then GENERATE_ALLOW_LIST and ENABLE_ALLOW_LIST('APP') with the defaults. The month-end report (a GROUP BY over
#   ORDERS) is not part of the capture.
#
#   CAPTURE  : asserted: ENABLE_ALLOW_LIST with the defaults is ENFORCE_ALL with BLOCK = N; the month-end report runs
#              and is only logged ("SQL violation", "Allowed"); the allow list holds the client's IP, OS user and
#              OS program, and the program includes the client's host name; SYS can't be captured (ORA-47621).
#   BLOCK    : BLOCK = TRUE. Asserted: the captured lookup runs with other literals, case and spacing; the month-end
#              report, the same lookup with its columns swapped, and the same lookup with a bind variable instead of
#              a literal fail with ORA-47605.
#   RELEASE  : asserted: after a deploy adds a column to the UPDATE inside MARK_PAID, calling MARK_PAID fails with
#              ORA-47605 (raised inside APP.MARK_PAID); the call itself is still on the allow list.
#   NEWHOST  : the same app from another host. Asserted: appsrv2 can't log in (ORA-47605, "Context violation");
#              allowing its IP isn't enough; allowing its exact program name ("sqlplus@appsrv2 ...") lets it in;
#              appsrv3 is refused again, and "sqlplus@%" doesn't match it; with ENFORCE_SQL appsrv3 logs in and only
#              its SQL is checked; back on ENFORCE_ALL, a bare "%" program lets appsrv4 in.
#   RECOVER  : the month-end report is blocked in an open session. Asserted: APPEND_ALLOW_LIST from the violation
#              log fixes it in that same session without a reconnect, and also allows every other statement in the
#              log (the swapped-column probe); APPEND_ALLOW_LIST_SINGLE_SQL with the report's signature allows only
#              the report.
#   LOGONLY  : BLOCK = FALSE. Asserted: 100,000 executions of one statement that isn't on the list write 100,000
#              violation rows (SYS.VIOLATION_LOG$ in SYSAUX, size printed); PURGE_LOG empties it.
#   JOBS     : a job created by APP runs an UPDATE that isn't on the list. Asserted: by default (EXCLUDE_JOBS = Y) it
#              runs as APP with nothing logged; with INCLUDE(SCHEDULER_JOB) it fails with ORA-47605, a context
#              violation, because the job slave's context isn't on the allow list.
#   OVERHEAD : one session, 200,000 executions of an allowed statement in PL/SQL, allow list enforced vs disabled
#              (printed; asserted only that the difference is small).
#
#   ./run.sh up         # start Oracle (first run pulls the image)
#   ./run.sh capture | block | release | newhost | recover | logonly | jobs | overhead
#   ./run.sh all        # every drill
#   ./run.sh sql        # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-sql-firewall-lab
IMAGE=gvenzl/oracle-free:latest
export LAB_PORT="${LAB_PORT:-1521}"
APP="app/App_Passw0rd1@localhost:1521/FREEPDB1"
FW="fwadm/Fw_Passw0rd1@localhost:1521/FREEPDB1"
REPORT="select customer, sum(amount) from orders group by customer order by 2 desc fetch first 3 rows only;"

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
sql_as() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$1" 2>&1 || true; }
run_sys() { { printf 'alter session set container = FREEPDB1;\n'; cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "/ as sysdba" 2>&1 || true; }
app() { sql_as "$APP"; }
fw()  { sql_as "$FW"; }
val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | fw | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | head -1; }
sys_val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | run_sys | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | grep -v '^Session altered' | head -1; }
net() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$C"; }
# remote <host>: run the script on stdin as APP from a new client container with that host name
remote() {
  { cat; printf '\nexit\n'; } | docker run --rm -i --network "$(net)" --hostname "$1" --entrypoint sqlplus "$IMAGE" \
    -s -L "app/App_Passw0rd1@oracle:1521/FREEPDB1" 2>&1 || true
}
blocked() { printf '%s\n' "$1" | grep -q 'ORA-47605'; }
fwcall() { printf 'exec %s\n' "$1" | fw | grep -E 'ORA-' && die "$1 failed" || true; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

# the "daytime" workload: what APP did while the capture ran
daytime() {
  app <<'EOF' >/dev/null
variable b number
exec :b := 1
select customer, amount from orders where id = 1;
select customer, amount from orders where id = 2;
update orders set status = 'SHIPPED' where id = 3;
commit;
exec mark_paid(4)
commit;
EOF
}

prepare() {
  local m
  m=$(docker exec -i "$C" sqlplus -s -L "/ as sysdba" < scripts/app.sql 2>&1 || true)
  printf '%s\n' "$m" | grep -q 'ROWS=1000' || die "APP schema not created: $m"
  printf 'exec dbms_sql_firewall.enable\n' | run_sys >/dev/null   # idempotent; needs no restart
  [ "$(sys_val "select status from dba_sql_firewall_status;")" = "ENABLED" ] || die "SQL Firewall not enabled"
  fwcall "dbms_sql_firewall.create_capture('APP')"
  daytime
  fwcall "dbms_sql_firewall.stop_capture('APP')"
  fwcall "dbms_sql_firewall.generate_allow_list('APP')"
  fwcall "dbms_sql_firewall.enable_allow_list('APP')"
}
block_on()  { fwcall "dbms_sql_firewall.update_allow_list_enforcement('APP', block => TRUE)"; }
flush()     { fwcall "dbms_sql_firewall.flush_logs"; }
violations() { flush; val "select count(*) from dba_sql_firewall_violations where username = 'APP'$1;"; }

cmd_capture() {
  echo "== CAPTURE: capture the daytime workload, generate the allow list, ENABLE_ALLOW_LIST('APP') with defaults"
  local e b n o p
  e=$(val "select enforce from dba_sql_firewall_allow_lists where username = 'APP';")
  b=$(val "select block from dba_sql_firewall_allow_lists where username = 'APP';")
  [ "$e" = "ENFORCE_ALL" ] && [ "$b" = "N" ] || die "expected ENFORCE_ALL / BLOCK N, got $e / $b"
  ok "the allow list is ENABLED with ENFORCE_ALL and BLOCK = N (the default)"
  echo "   allowed SQL: $(val "select count(*) from dba_sql_firewall_allowed_sql where username = 'APP';") statements"
  p=$(val "select os_program from dba_sql_firewall_allowed_os_prog where username = 'APP';")
  echo "   allowed context: IP $(val "select ip_address from dba_sql_firewall_allowed_ip_addr where username = 'APP';"), OS user $(val "select os_user from dba_sql_firewall_allowed_os_user where username = 'APP';"), program '$p'"
  [[ "$p" == *"@dbhost"* ]] || die "expected the client's host name in the allowed program, got '$p'"
  ok "the allowed OS program contains the client's host name ('$p')"
  o=$(printf '%s\n' "$REPORT" | app)
  blocked "$o" && die "the month-end report was blocked with BLOCK = N"
  printf '%s\n' "$o" | grep -q 'cust' || die "the month-end report returned nothing: $o"
  n=$(violations " and cause = 'SQL violation' and firewall_action = 'Allowed'")
  [ "$n" -ge 1 ] || die "expected the report in the violation log as Allowed, got $n"
  ok "the month-end report (never captured) ran: it's only logged, as 'SQL violation' / 'Allowed'"
  o=$(printf "exec dbms_sql_firewall.create_capture('SYS')\n" | fw)
  printf '%s\n' "$o" | grep -q 'ORA-47621' || die "expected ORA-47621 for SYS: $o"
  ok "SYS can't be captured or protected: ORA-47621"
}

cmd_block() {
  echo "== BLOCK: UPDATE_ALLOW_LIST_ENFORCEMENT('APP', block => TRUE)"
  block_on
  local o
  o=$(printf "select customer, amount from orders where id = 7;\nSELECT Customer,   AMOUNT from ORDERS where ID=8;\n" | app)
  blocked "$o" && die "the captured lookup was blocked with other literals: $o"
  [ "$(printf '%s\n' "$o" | grep -c 'cust')" = "2" ] || die "expected two rows: $o"
  ok "the captured lookup runs with another literal, and with other case and spacing"
  o=$(printf '%s\n' "$REPORT" | app)
  blocked "$o" || die "the month-end report was not blocked: $o"
  ok "the month-end report: ORA-47605: SQL Firewall violation"
  o=$(printf "select amount, customer from orders where id = 7;\n" | app)
  blocked "$o" || die "the swapped-column lookup was not blocked: $o"
  ok "the same lookup with its columns swapped: ORA-47605"
  o=$(printf "variable b number\nexec :b := 7\nselect customer, amount from orders where id = :b;\n" | app)
  printf '%s\n' "$o" | grep -q 'PL/SQL procedure successfully completed' || die "the bind assignment itself failed: $o"
  [ "$(printf '%s\n' "$o" | grep -c 'ORA-47605')" = "1" ] || die "expected exactly one ORA-47605 (the SELECT): $o"
  ok "the same lookup with a bind variable instead of a literal: ORA-47605"
}

cmd_release() {
  echo "== RELEASE: a deploy changes the UPDATE inside MARK_PAID (the call itself doesn't change)"
  block_on
  local o
  o=$(printf "exec mark_paid(5)\nrollback;\n" | app)
  blocked "$o" && die "MARK_PAID was blocked before the change: $o"
  ok "before the deploy: exec mark_paid(5) works"
  run_sys <<'EOF' >/dev/null
create or replace procedure app.mark_paid(p_id number) as
begin
  update app.orders set status = 'PAID', amount = amount where id = p_id;
end;
/
EOF
  o=$(printf "exec mark_paid(6)\nrollback;\n" | app)
  blocked "$o" || die "MARK_PAID was not blocked after the change: $o"
  printf '%s\n' "$o" | grep -q 'at "APP.MARK_PAID"' || die "expected the error inside APP.MARK_PAID: $o"
  ok "after the deploy: ORA-47605 raised inside APP.MARK_PAID (the SQL inside PL/SQL is checked too)"
}

cmd_newhost() {
  echo "== NEWHOST: the same application from another server"
  block_on
  local o ip c
  o=$(printf "select customer, amount from orders where id = 1;\n" | remote appsrv2)
  blocked "$o" || die "appsrv2 was not refused: $o"
  printf '%s\n' "$o" | grep -q 'SP2-0751' || die "expected the login itself to fail: $o"
  flush
  c=$(val "select cause || ' / ' || client_program from dba_sql_firewall_violations where username = 'APP' and client_program like '%appsrv2%' fetch first 1 row only;")
  ip=$(val "select ip_address from dba_sql_firewall_violations where username = 'APP' and client_program like '%appsrv2%' fetch first 1 row only;")
  [[ "$c" == "Context violation"* ]] || die "expected a context violation, got '$c'"
  ok "appsrv2 can't even log in: ORA-47605 at connect ($c, IP $ip)"
  fwcall "dbms_sql_firewall.add_allowed_context('APP', dbms_sql_firewall.ip_address, '$ip')"
  o=$(printf "select customer, amount from orders where id = 1;\n" | remote appsrv2)
  blocked "$o" || die "appsrv2 got in with only its IP allowed: $o"
  ok "allowing appsrv2's IP isn't enough: still ORA-47605"
  fwcall "dbms_sql_firewall.add_allowed_context('APP', dbms_sql_firewall.os_program, 'sqlplus@appsrv2 (TNS V1-V3)')"
  o=$(printf "select customer, amount from orders where id = 1;\n" | remote appsrv2)
  blocked "$o" && die "appsrv2 still refused with its program allowed: $o"
  printf '%s\n' "$o" | grep -q 'cust1' || die "appsrv2 got no row: $o"
  ok "allowing 'sqlplus@appsrv2 (TNS V1-V3)' lets appsrv2 in"
  fwcall "dbms_sql_firewall.add_allowed_context('APP', dbms_sql_firewall.ip_address, '%')"
  fwcall "dbms_sql_firewall.add_allowed_context('APP', dbms_sql_firewall.os_program, 'sqlplus@%')"
  o=$(printf "select customer, amount from orders where id = 1;\n" | remote appsrv3)
  blocked "$o" || die "appsrv3 got in: $o"
  ok "appsrv3, with any IP allowed and 'sqlplus@%' added: refused (the program isn't matched as a pattern)"
  fwcall "dbms_sql_firewall.update_allow_list_enforcement('APP', enforce => dbms_sql_firewall.enforce_sql)"
  o=$(printf "select customer, amount from orders where id = 1;\n%s\n" "$REPORT" | remote appsrv3)
  printf '%s\n' "$o" | grep -q 'cust1' || die "appsrv3 didn't get in with ENFORCE_SQL: $o"
  blocked "$o" || die "the report from appsrv3 was not blocked with ENFORCE_SQL: $o"
  ok "with ENFORCE_SQL appsrv3 logs in and runs the lookup; its month-end report is still blocked"
  fwcall "dbms_sql_firewall.update_allow_list_enforcement('APP', enforce => dbms_sql_firewall.enforce_all)"
  fwcall "dbms_sql_firewall.add_allowed_context('APP', dbms_sql_firewall.os_program, '%')"
  o=$(printf "select customer, amount from orders where id = 1;\n" | remote appsrv4)
  printf '%s\n' "$o" | grep -q 'cust1' || die "appsrv4 didn't get in with program '%': $o"
  ok "back on ENFORCE_ALL, a bare '%' as the program lets appsrv4 in (it allows any program)"
}

cmd_recover() {
  echo "== RECOVER: the month-end report is blocked in an open session; fix it from the violation log"
  block_on
  local o n0 n1 sigr
  docker exec -i "$C" bash -c "cat > /tmp/pool.sql; rm -f /tmp/pool.out" <<EOF
prompt FIRST
$REPORT
host sleep 15
prompt SECOND
$REPORT
exit
EOF
  docker exec -d "$C" bash -c "sqlplus -s -L $APP @/tmp/pool.sql > /tmp/pool.out 2>&1"
  sleep 4
  printf "select amount, customer from orders where id = 7;\n" | app >/dev/null   # a probe, also blocked
  n0=$(val "select count(*) from dba_sql_firewall_allowed_sql where username = 'APP';")
  flush
  fwcall "dbms_sql_firewall.append_allow_list('APP', dbms_sql_firewall.violation_log)"
  n1=$(val "select count(*) from dba_sql_firewall_allowed_sql where username = 'APP';")
  sleep 16
  o=$(docker exec "$C" cat /tmp/pool.out)
  printf '%s\n' "$o" | sed -n '/FIRST/,/SECOND/p' | grep -q 'ORA-47605' || die "the first report wasn't blocked: $o"
  printf '%s\n' "$o" | sed -n '/SECOND/,$p' | grep -q 'cust' || die "the second report (same session) didn't run: $o"
  ok "APPEND_ALLOW_LIST(VIOLATION_LOG): the same open session runs the report (allowed SQL $n0 -> $n1)"
  o=$(printf "select amount, customer from orders where id = 7;\n" | app)
  blocked "$o" && die "the probe is still blocked: $o"
  ok "...and the swapped-column probe that was in the same log is now allowed too"
  prepare; block_on
  printf '%s\n%s\n' "$REPORT" "select amount, customer from orders where id = 7;" | app >/dev/null
  flush
  sigr=$(val "select sql_signature from dba_sql_firewall_violations where username = 'APP' and sql_text like 'SELECT CUSTOMER,SUM%' fetch first 1 row only;")
  [ -n "$sigr" ] || die "no signature for the report in the violation log"
  fwcall "dbms_sql_firewall.append_allow_list_single_sql(username => 'APP', sql_signature => '$sigr', current_user => 'APP', top_level => 'Y')"
  o=$(printf '%s\n' "$REPORT" | app)
  blocked "$o" && die "the report is still blocked after APPEND_ALLOW_LIST_SINGLE_SQL: $o"
  o=$(printf "select amount, customer from orders where id = 7;\n" | app)
  blocked "$o" || die "the probe got allowed by APPEND_ALLOW_LIST_SINGLE_SQL: $o"
  ok "APPEND_ALLOW_LIST_SINGLE_SQL with the report's signature: the report runs, the probe is still blocked"
}

cmd_logonly() {
  echo "== LOGONLY: BLOCK = FALSE, one statement that isn't on the list, 100,000 executions"
  local v0 v1 s0 s1 o
  v0=$(violations "")
  s0=$(sys_val "select round(sum(bytes)/1048576, 1) from dba_segments where owner = 'SYS' and segment_name = 'VIOLATION_LOG\$';")
  o=$(app <<'EOF'
set serveroutput on
declare n number; t number := dbms_utility.get_time;
begin
  for i in 1 .. 100000 loop
    select amount into n from orders where id = mod(i, 1000) + 1;
  end loop;
  dbms_output.put_line('SECONDS=' || round((dbms_utility.get_time - t) / 100, 2));
end;
/
EOF
)
  blocked "$o" && die "blocked with BLOCK = FALSE: $o"
  v1=$(violations "")
  s1=$(sys_val "select round(sum(bytes)/1048576, 1) from dba_segments where owner = 'SYS' and segment_name = 'VIOLATION_LOG\$';")
  echo "   the loop: $(printf '%s\n' "$o" | grep -o 'SECONDS=[0-9.]*' | cut -d= -f2) s; violation rows $v0 -> $v1; SYS.VIOLATION_LOG\$ $s0 -> $s1 MB (SYSAUX)"
  [ $(( v1 - v0 )) -ge 100000 ] || die "expected >= 100000 new violation rows, got $(( v1 - v0 ))"
  ok "every execution was logged: $(( v1 - v0 )) new violation rows"
  echo "   (on a fresh volume VIOLATION_LOG\$ grows by ~13 MB; after an earlier PURGE_LOG it reuses the freed space)"
  fwcall "dbms_sql_firewall.purge_log(username => 'APP', log_type => dbms_sql_firewall.violation_log)"
  [ "$(violations "")" = "0" ] || die "violations left after PURGE_LOG"
  ok "PURGE_LOG(username => 'APP', log_type => VIOLATION_LOG) empties it"
}

job_run() {  # job_run: run APP.NIGHTLY in a job slave; print "<status> <error#> <ORDERS 12 customer> <amount>"
  printf "exec dbms_scheduler.run_job('APP.NIGHTLY', use_current_session => false)\nexec dbms_session.sleep(6)\n" | run_sys >/dev/null
  echo "$(sys_val "select status || ' ' || error# from dba_scheduler_job_run_details where owner = 'APP' and job_name = 'NIGHTLY' order by log_id desc fetch first 1 row only;") $(sys_val "select customer || ' ' || amount from app.orders where id = 12;")"
}
cmd_jobs() {
  echo "== JOBS: APP creates a scheduler job that runs an UPDATE that isn't on the list"
  local r v c
  app <<'SQL' >/dev/null
begin
  dbms_scheduler.create_job('NIGHTLY', job_type => 'PLSQL_BLOCK', enabled => false, job_action =>
    'begin update orders set customer = sys_context(''userenv'', ''session_user''), amount = amount + 1 where id = 12; commit; end;');
end;
/
SQL
  [ "$(sys_val "select job_creator from dba_scheduler_jobs where owner = 'APP' and job_name = 'NIGHTLY';")" = "APP" ] || die "the job wasn't created by APP"
  block_on
  fwcall "dbms_sql_firewall.purge_log(username => 'APP')"
  [ "$(val "select exclude_jobs from dba_sql_firewall_status;")" = "Y" ] || die "expected EXCLUDE_JOBS = Y by default"
  r=$(job_run); v=$(violations "")
  [ "$r" = "SUCCEEDED 0 APP 121" ] || die "expected the job to run as APP and set 121, got '$r'"
  [ "$v" = "0" ] || die "expected no violation from the excluded job, got $v"
  ok "EXCLUDE_JOBS = Y (the default): the job ran the UPDATE as APP (amount 120 -> 121), nothing checked or logged"
  fwcall "dbms_sql_firewall.include(dbms_sql_firewall.scheduler_job)"
  r=$(job_run)
  c=$(violations " and cause = 'Context violation'")
  [ "$r" = "FAILED 47605 APP 121" ] || die "expected the included job to fail with ORA-47605, got '$r'"
  [ "$c" -ge 1 ] || die "expected a context violation from the job slave, got $c"
  ok "INCLUDE(SCHEDULER_JOB): the same job fails with ORA-47605, a context violation (the job slave isn't on the list)"
  fwcall "dbms_sql_firewall.exclude(dbms_sql_firewall.scheduler_job)"
}

cmd_overhead() {
  echo "== OVERHEAD: 200,000 executions of an allowed statement in PL/SQL, enforced vs disabled"
  local loop on off a b
  loop="set serveroutput on
declare n number; t number := dbms_utility.get_time;
begin
  for i in 1 .. 200000 loop
    select amount into n from orders where id = mod(i, 1000) + 1;
  end loop;
  dbms_output.put_line('SECONDS=' || round((dbms_utility.get_time - t) / 100, 2));
end;
/"
  printf '%s\n' "$loop" | app >/dev/null       # BLOCK = FALSE: the loop and its SELECT are logged
  flush
  fwcall "dbms_sql_firewall.append_allow_list('APP', dbms_sql_firewall.violation_log)"
  fwcall "dbms_sql_firewall.purge_log(username => 'APP', log_type => dbms_sql_firewall.violation_log)"
  block_on
  on=""; for _ in 1 2 3; do on="$on $(printf '%s\n' "$loop" | app | grep -o 'SECONDS=[0-9.]*' | cut -d= -f2)"; done
  [ "$(violations "")" = "0" ] || die "the loop was not fully allowed"
  fwcall "dbms_sql_firewall.disable_allow_list('APP')"
  off=""; for _ in 1 2 3; do off="$off $(printf '%s\n' "$loop" | app | grep -o 'SECONDS=[0-9.]*' | cut -d= -f2)"; done
  echo "   enforced (BLOCK = TRUE):$on s; allow list disabled:$off s"
  a=$(printf '%s\n' $on | sort -n | head -1); b=$(printf '%s\n' $off | sort -n | head -1)
  awk -v a="$a" -v b="$b" 'BEGIN { exit !(a <= b * 1.5 + 0.2) }' || die "enforcement much slower: $a vs $b"
  ok "the best enforced run ($a s) is within 50% of the best disabled run ($b s)"
}

cmd_up() { docker compose up -d; wait_healthy; }

cmd_all() {
  local d
  docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null
  for d in capture block release newhost recover logonly jobs overhead; do prepare; "cmd_$d"; done
  echo; echo ">> ALL DRILLS PASSED ($(printf 'set heading off pages 0\nselect version_full from v$instance;\nexit\n' | docker exec -i "$C" sqlplus -s -L "/ as sysdba" | tr -d ' \r\n'))"
}

case "${1:-}" in
  up) cmd_up ;;
  capture|block|release|newhost|recover|logonly|jobs|overhead) wait_healthy; prepare; "cmd_$1" ;;
  all) wait_healthy; cmd_all ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,45p' "$0"; exit 1 ;;
esac
