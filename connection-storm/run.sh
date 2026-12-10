#!/usr/bin/env bash
# Connection storm lab — driver. ORA-00020 / ORA-12516 on Oracle AI Database 26ai Free.
# Everything runs via `docker exec` / `docker run`, so you only need Docker. An "app server" is a short-lived client
# container from the same image, with its own hostname (appsrv1, appsrv2, ...), that opens many SQL*Plus connections
# as APP through the listener: a stand-in for an application's connection pool.
# Companion to the post on ORA-00020 / ORA-12516.
#
#   Every drill starts from RESET: PROCESSES = 200 (the image's value; a restart if it isn't), the PDB's SESSIONS at
#   the CDB value, no SQLNET.EXPIRE_TIME in the server's sqlnet.ora, no APP sessions, no client containers.
#
#   STORM  : 150 logins at once, each holding its session 15 s. Asserted: some fail; the failures are ORA-12516 and
#            ORA-12537 (no client sees ORA-00020); when any client got ORA-12537, ORA-00020 is in the alert log or
#            the trace files.
#   DBA    : the instance is full (an app server with 150 idle connections). Asserted: SYSTEM through the listener is
#            refused; a local SYSDBA login still gets in; a further local SYSDBA login gets ORA-00020; sqlplus -prelim
#            connects.
#   RAISE  : asserted: ALTER SYSTEM SET processes fails with ORA-02095 at any value, even though V$PARAMETER says
#            ISSYS_MODIFIABLE = IMMEDIATE; SCOPE = SPFILE plus a restart gives 300 (SESSIONS derives 472); the same
#            150-login storm then gets in completely. PROCESSES goes back to 200 afterwards.
#   GHOSTS : appsrv1 opens 80 idle connections, then "crashes" (its network is cut, then it's killed). Asserted: all 80
#            sessions are still there a minute later; appsrv1 comes back and opens 80 again, and fewer than 80 get in;
#            killing only the sessions that logged on before the crash frees their processes and leaves the live
#            ones; stopping appsrv1 normally (its host still up) then removes its live sessions at once.
#   DCD    : appsrv2 connects 20 sessions, then SQLNET.EXPIRE_TIME = 1 is added, then appsrv3 connects 20; both
#            crash. Asserted: appsrv3's 20 are gone within 3 minutes; appsrv2's 20 are all still there.
#   PDBCAP : SESSIONS = 60 set in the PDB, 120 logins at once. Asserted: at most 60 get in, and processes stay
#            well below PROCESSES (<= 170 of 200); the rest fail with
#            ORA-12523, ORA-28547 or ORA-12516 (no client sees ORA-00018); SYSTEM through the
#            listener can't reach the PDB, but the CDB root can and a SYSDBA in the root can switch into the PDB.
#
#   ./run.sh up         # start Oracle (first run pulls the image)
#   ./run.sh storm | dba | raise | ghosts | dcd | pdbcap
#   ./run.sh all        # every drill, about 6 minutes
#   ./run.sh sql        # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-connection-storm-lab
IMAGE=gvenzl/oracle-free:latest
export LAB_PORT="${LAB_PORT:-1521}"
APPCS="app/App_Passw0rd1@oracle:1521/FREEPDB1"
SQLNET=/opt/oracle/product/26ai/dbhomeFree/network/admin/sqlnet.ora

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
sys() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "/ as sysdba" 2>&1 || true; }
sys_val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | sys | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | grep -v '^Session altered' | head -1; }
pdb_val() { sys_val "alter session set container = FREEPDB1;
$1"; }
net() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$C"; }
app_sessions() { sys_val "select count(*) from v\$session where username = 'APP';"; }
procs() { sys_val "select count(*) from v\$process;"; }
alert_count() { docker exec "$C" bash -c "grep -c '$1' /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log || true"; }
fg_procs() { sys_val "select count(*) from v\$process where background is null;"; }
# trace_mark / traces_with <text>: trace files written since the mark that contain the text (the alert log throttles
# ORA-00020 to one line a minute and points to the trace files for the rest)
trace_mark() { docker exec "$C" touch /tmp/trace.mark; }
traces_with() { docker exec "$C" bash -c "find /opt/oracle/diag/rdbms/free/FREE/trace -name '*.trc' -newer /tmp/trace.mark -print0 | xargs -0 -r grep -l '$1' | wc -l"; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

restart_db() { printf 'shutdown immediate\nstartup\n' | sys >/dev/null; wait_healthy >/dev/null; }

# burst <n> <hold s> [connect string]: n logins at once from a throwaway client; prints "CONNECTED"/"ORA-x" counts
burst() {
  docker run --rm -i --network "$(net)" --entrypoint bash "$IMAGE" -s -- "$1" "$2" "${3:-$APPCS}" <<'EOF'
mkdir -p /tmp/s
for i in $(seq 1 "$1"); do
  ( printf "set heading off feedback off\nselect 'CONNECTED' from dual;\nexec dbms_session.sleep($2)\nexit\n" |
      sqlplus -s -L "$3" > /tmp/s/$i.out 2>&1 ) &
done
wait
for f in /tmp/s/*.out; do grep -o -m1 'CONNECTED\|ORA-[0-9]*' "$f" || echo NOTHING; done | sort | uniq -c
EOF
}
count_of() { printf '%s\n' "$1" | awk -v k="$2" '$2 == k {print $1}' | head -1 | grep . || echo 0; }

# pool <host> <n>: an "app server" that opens n idle connections and keeps them until it's stopped
pool() {
  docker run -d --rm --name "$1" --hostname "$1" --network "$(net)" --entrypoint bash "$IMAGE" -c "
    for i in \$(seq $2); do
      ( (printf 'set heading off feedback off\nselect '\''CONNECTED'\'' from dual;\n'; sleep 3600) |
          sqlplus -s -L $APPCS > /tmp/\$i.out 2>&1 & )
    done; sleep 3600" >/dev/null
}
pool_result() { docker exec "$1" bash -c 'for f in /tmp/*.out; do grep -o -m1 "CONNECTED\|ORA-[0-9]*" "$f" || echo NOTHING; done | sort | uniq -c'; }
# wait until the pool on <host> has settled (every client has printed something)
pool_settle() {
  for _ in $(seq 1 30); do
    [ "$(docker exec "$1" bash -c 'grep -l "CONNECTED\|ORA-" /tmp/*.out 2>/dev/null | wc -l')" = "$2" ] && return 0
    sleep 2
  done
  die "pool on $1 didn't settle"
}
crash() { docker network disconnect -f "$(net)" "$1"; docker kill "$1" >/dev/null; }   # no FIN, no RST: the host is gone
host_sessions() { sys_val "select count(*) from v\$session where username = 'APP' and machine = '$1';"; }

# kill_where [extra predicate]: KILL SESSION ... IMMEDIATE every APP session (matching the predicate); a kill that
# raises an error (ORA-00031 etc.) is skipped, not fatal. Prints how many kills raised an error.
kill_where() {
  printf '%s\n' "set heading off feedback off serveroutput on" \
    "declare e number := 0; c varchar2(20); begin" \
    "  for s in (select sid, serial# from v\$session where username = 'APP' ${1:-}) loop" \
    "    begin execute immediate 'alter system kill session ''' || s.sid || ',' || s.serial# || ''' immediate';" \
    "    exception when others then e := e + 1; c := nvl(c, 'ORA' || to_char(sqlcode, 'S00000')); end;" \
    "  end loop; dbms_output.put_line('KILL_ERRORS=' || e || ' ' || c); end;" "/" | sys | grep -o 'KILL_ERRORS=.*' | cut -d= -f2
}
kill_app_sessions() {
  for _ in 1 2 3; do
    kill_where >/dev/null
    for _ in $(seq 1 20); do [ "$(app_sessions)" = "0" ] && return 0; sleep 1; done
  done
  die "APP sessions didn't go away"
}

reset() {
  docker ps -q --filter name='^appsrv' | xargs -r docker kill >/dev/null 2>&1 || true
  docker exec "$C" bash -c "sed -i '/EXPIRE_TIME/d' $SQLNET"
  printf '%s\n' "alter session set container = FREEPDB1;" \
    "begin execute immediate 'create user app identified by App_Passw0rd1'; exception when others then null; end;" "/" \
    "grant create session to app;" | sys >/dev/null
  if [ "$(sys_val "select value from v\$spparameter where name = 'processes';")" != "200" ] ||
     [ "$(sys_val "select value from v\$parameter where name = 'processes';")" != "200" ]; then
    printf 'alter system set processes = 200 scope = spfile;\n' | sys >/dev/null
    restart_db
  fi
  local cdb
  cdb=$(sys_val "select value from v\$parameter where name = 'sessions';")
  printf 'alter session set container = FREEPDB1;\nalter system set sessions = %s;\n' "$cdb" | sys >/dev/null
  [ "$(pdb_val "select value from v\$parameter where name = 'sessions';")" = "$cdb" ] || die "PDB SESSIONS not reset"
  kill_app_sessions
  # killed sessions can hold their process a while longer: wait until only a few foreground processes are left
  for _ in $(seq 1 60); do [ "$(fg_procs)" -le 10 ] && break; sleep 2; done
  [ "$(fg_procs)" -le 10 ] || die "foreground processes didn't drop: $(fg_procs)"
  # the listener may still be refusing logins on the count from the previous drill: have LREG send the current one
  printf 'alter system register;\n' | sys >/dev/null; sleep 3
}

cmd_up() { docker compose up -d; wait_healthy; reset; }

cmd_storm() {
  echo "== STORM: 150 logins at once through the listener, each holding its session 15 s (PROCESSES = 200)"
  reset
  echo "   processes in use before: $(procs) of $(sys_val "select value from v\$parameter where name = 'processes';") (background processes)"
  local a0 r n f t
  a0=$(alert_count 'ORA-00020'); trace_mark
  r=$(burst 150 15); printf '%s\n' "$r" | sed 's/^/   /'
  n=$(count_of "$r" CONNECTED)
  [ "$n" -lt 150 ] || die "all 150 got in; expected the process limit to stop some"
  f=$(printf '%s\n' "$r" | awk '$2 != "CONNECTED" {print $2}' | sort -u | tr '\n' ' ')
  printf '%s\n' "$r" | grep -q 'ORA-00020' && die "a client saw ORA-00020"
  printf '%s\n' "$r" | awk '$2 != "CONNECTED"' | grep -qv 'ORA-12516\|ORA-12537' && die "unexpected client errors: $f"
  ok "$n of 150 got in; the rest failed with $f(no client saw ORA-00020)"
  # ORA-12516 is the listener refusing before any server process starts; only a login that got a process past the
  # limit (the client sees ORA-12537) leaves ORA-00020 on the database side. Which of the two a burst gets is timing.
  t=$(traces_with 'ORA-00020')
  if [ "$(count_of "$r" ORA-12537)" -gt 0 ]; then
    [ $(( $(alert_count 'ORA-00020') - a0 + t )) -gt 0 ] || die "clients got ORA-12537 but no ORA-00020 in the alert log or the trace files"
    ok "ORA-00020 on the database side: $(( $(alert_count 'ORA-00020') - a0 )) new alert log line(s) (at most one a minute), $t trace file(s)"
  else
    ok "every refusal was the listener's ORA-12516 this time, so no server process hit the limit (no ORA-00020 expected)"
  fi
}

cmd_dba() {
  echo "== DBA: the instance is full; who can still log in?"
  reset
  # one pool normally fills it; if the listener refused early on an old count, refresh the count and add another pool
  local o k
  for k in 1 2 3 4; do
    pool "appsrv$k" 150; pool_settle "appsrv$k" 150
    echo "   appsrv$k (150 connections): $(pool_result "appsrv$k" | tr -s ' \n' ' ')   processes now $(procs)"
    printf 'alter system register;\n' | sys >/dev/null; sleep 3
    [ "$(procs)" -ge 185 ] && break
  done
  [ "$(procs)" -ge 185 ] || die "the instance didn't fill up: $(procs) of 200 processes"
  o=$(printf "set heading off feedback off\nselect 'SYSTEM_IN' from dual;\nexit\n" |
      docker exec -i "$C" sqlplus -s -L "system/Lab_Passw0rd1@localhost:1521/FREEPDB1" 2>&1 | grep -o -m1 'SYSTEM_IN\|ORA-[0-9]*' || true)
  [ "$o" != "SYSTEM_IN" ] || die "SYSTEM got in through the listener"
  ok "SYSTEM through the listener: $o"
  local hold1 o2
  local_sysdba() { docker exec -d "$C" bash -c "(printf \"select 'SYSDBA_'||'IN' from dual;\\n\"; sleep 30) | sqlplus -s -L / as sysdba > /tmp/$1.out 2>&1"; }
  settled() { docker exec "$C" bash -c "grep -l 'SYSDBA_IN\|ORA-' $1 2>/dev/null | wc -l"; }
  local_sysdba dba1
  for _ in $(seq 1 30); do [ "$(settled /tmp/dba1.out)" = "1" ] && break; sleep 1; done
  docker exec "$C" grep -q 'SYSDBA_IN' /tmp/dba1.out || die "the first local SYSDBA login didn't get in: $(docker exec "$C" cat /tmp/dba1.out)"
  ok "a local SYSDBA login (bequeath, no listener) still got in"
  for i in 1 2 3 4 5 6; do local_sysdba "dba_x$i"; done
  for _ in $(seq 1 30); do [ "$(settled '/tmp/dba_x*.out')" = "6" ] && break; sleep 1; done
  o2=$(docker exec "$C" bash -c 'grep -l ORA-00020 /tmp/dba_x*.out 2>/dev/null | wc -l')
  [ "$o2" -ge 1 ] || die "six more local SYSDBA logins all got in"
  ok "of six more local SYSDBA logins, $o2 got ORA-00020: the listener stopped short of the limit, local logins took the last slots"
  hold1=$(printf 'oradebug setmypid\n' | docker exec -i "$C" sqlplus -s -L -prelim "/ as sysdba" 2>&1 || true)
  printf '%s\n' "$hold1" | grep -q 'Statement processed' || die "sqlplus -prelim failed: $hold1"
  ok "sqlplus -prelim / as sysdba still connects (no SQL; oradebug works)"
  docker ps -q --filter name='^appsrv' | xargs -r docker kill >/dev/null
  # the local SYSDBA sessions end on their own (they sleep 30 s)
  for _ in $(seq 1 40); do docker exec "$C" pgrep -x sqlplus >/dev/null || break; sleep 1; done
  docker exec "$C" bash -c 'rm -f /tmp/dba*.out'
}

cmd_raise() {
  echo "== RAISE: raise PROCESSES"
  reset
  local m o v
  m=$(sys_val "select issys_modifiable from v\$parameter where name = 'processes';")
  echo "   V\$PARAMETER.ISSYS_MODIFIABLE for processes: $m"
  for v in 300 200 150; do
    o=$(printf 'alter system set processes = %s scope = memory;\n' "$v" | sys)
    printf '%s\n' "$o" | grep -q 'ORA-02095' || die "ALTER SYSTEM SET processes = $v didn't fail with ORA-02095: $o"
  done
  ok "ALTER SYSTEM SET processes fails with ORA-02097 / ORA-02095 at 300, at 200 (its own value) and at 150"
  printf 'alter system set processes = 300 scope = spfile;\n' | sys >/dev/null
  local t0=$SECONDS
  restart_db
  echo "   restart: $((SECONDS - t0)) s"
  [ "$(sys_val "select value from v\$parameter where name = 'processes';")" = "300" ] || die "PROCESSES isn't 300 after the restart"
  ok "SCOPE = SPFILE + restart: PROCESSES = 300, SESSIONS = $(sys_val "select value from v\$parameter where name = 'sessions';") (derived: 1.5 x 300 + 22)"
  printf 'alter session set container = FREEPDB1;\nalter system set sessions = 472;\n' | sys >/dev/null
  o=$(burst 150 15); printf '%s\n' "$o" | sed 's/^/   /'
  [ "$(count_of "$o" CONNECTED)" = "150" ] || die "the same storm didn't get in completely with PROCESSES = 300"
  ok "the same 150-login storm: all 150 got in (the failures were the process limit, not the burst)"
  printf 'alter system set processes = 200 scope = spfile;\n' | sys >/dev/null
  restart_db
}

cmd_ghosts() {
  echo "== GHOSTS: an app server crashes and comes back"
  reset
  local before n1 n2 r crash_ts
  pool appsrv1 80; pool_settle appsrv1 80
  n1=$(host_sessions appsrv1); [ "$n1" = "80" ] || die "appsrv1 opened $n1 of 80"
  echo "   appsrv1 opened 80 idle connections; processes $(procs)"
  crash appsrv1
  crash_ts=$(sys_val "select to_char(systimestamp, 'YYYY-MM-DD HH24:MI:SS.FF3') from dual;")
  sleep 60
  n1=$(host_sessions appsrv1)
  [ "$n1" = "80" ] || die "after the crash $n1 of 80 sessions remained"
  ok "a minute after the crash all 80 sessions are still there (INACTIVE, machine appsrv1); processes $(procs)"
  pool appsrv1 80; pool_settle appsrv1 80
  r=$(pool_result appsrv1); printf '%s\n' "$r" | sed 's/^/   restarted appsrv1: /'
  n2=$(count_of "$r" CONNECTED)
  [ "$n2" -lt 80 ] || die "the restarted appsrv1 got all 80 in"
  ok "the restarted app server got $n2 of 80; V\$SESSION shows $(host_sessions appsrv1) sessions from machine appsrv1"
  echo "   by logon time (the ghosts are the old ones):"
  sys_val "select listagg(to_char(logon_time, 'HH24:MI') || ' x' || c, ', ') within group (order by t) from
           (select trunc(logon_time, 'MI') t, min(logon_time) logon_time, count(*) c from v\$session
            where username = 'APP' and machine = 'appsrv1' group by trunc(logon_time, 'MI'));" | sed 's/^/     /'
  before=$(procs)
  local errs
  for _ in 1 2 3; do   # a kill can raise an error (the session is then marked for kill); re-check and repeat
    errs=$(kill_where "and logon_time < to_date('${crash_ts%.*}', 'YYYY-MM-DD HH24:MI:SS')")
    echo "   KILL SESSION ... IMMEDIATE on the pre-crash sessions: errors raised: $errs"
    for _ in $(seq 1 20); do [ "$(host_sessions appsrv1)" = "$n2" ] && break; sleep 1; done
    [ "$(host_sessions appsrv1)" = "$n2" ] && break
  done
  [ "$(host_sessions appsrv1)" = "$n2" ] || die "after killing the ghosts appsrv1 has $(host_sessions appsrv1) sessions, expected $n2"
  ok "killing only the sessions that logged on before the crash: the $n2 live ones stay; processes $before -> $(procs)"
  docker stop -t 1 appsrv1 >/dev/null
  for _ in $(seq 1 30); do [ "$(host_sessions appsrv1)" = "0" ] && break; sleep 1; done
  [ "$(host_sessions appsrv1)" = "0" ] || die "after a normal stop $(host_sessions appsrv1) sessions remained"
  ok "a normal stop of the app server (its host still up) removed its $n2 live sessions at once"
}

cmd_dcd() {
  echo "== DCD: SQLNET.EXPIRE_TIME = 1, and which connections it covers"
  reset
  pool appsrv2 20; pool_settle appsrv2 20
  docker exec "$C" bash -c "echo 'SQLNET.EXPIRE_TIME = 1' >> $SQLNET"
  pool appsrv3 20; pool_settle appsrv3 20
  [ "$(host_sessions appsrv2)" = "20" ] && [ "$(host_sessions appsrv3)" = "20" ] || die "pools didn't connect"
  echo "   appsrv2: 20 connections made before EXPIRE_TIME was set; appsrv3: 20 made after. Both crash."
  crash appsrv2; crash appsrv3
  local t0=$SECONDS gone=""
  while [ $((SECONDS - t0)) -lt 180 ]; do
    if [ -z "$gone" ] && [ "$(host_sessions appsrv3)" = "0" ]; then gone=$((SECONDS - t0)); fi
    sleep 5
  done
  [ -n "$gone" ] || die "appsrv3's sessions were still there after 180 s"
  ok "appsrv3's 20 sessions (made after EXPIRE_TIME = 1) were gone ${gone} s after the crash"
  [ "$(host_sessions appsrv2)" = "20" ] || die "appsrv2 has $(host_sessions appsrv2) of 20 after 180 s"
  ok "appsrv2's 20 sessions (made before) were all still there after 180 s"
  docker exec "$C" bash -c "sed -i '/EXPIRE_TIME/d' $SQLNET"
  kill_app_sessions
}

cmd_pdbcap() {
  echo "== PDBCAP: SESSIONS = 60 in the PDB, then 120 logins at once (PROCESSES = 200)"
  reset
  printf 'alter session set container = FREEPDB1;\nalter system set sessions = 60;\n' | sys >/dev/null
  [ "$(pdb_val "select value from v\$parameter where name = 'sessions';")" = "60" ] || die "PDB SESSIONS not set"
  local a0 r n f o
  a0=$(alert_count 'ORA-00018')
  r=$(burst 120 20 &
      for _ in $(seq 1 30); do [ "$(app_sessions)" = "60" ] && break; sleep 1; done
      echo "PROCS $(procs)"
      o=$(printf "set heading off feedback off\nselect 'IN' from dual;\nexit\n" |
          docker exec -i "$C" sqlplus -s -L "system/Lab_Passw0rd1@localhost:1521/FREEPDB1" 2>&1 | grep -o -m1 'IN$\|ORA-[0-9]*' || true)
      echo "SYSTEM_PDB $o"
      o=$(printf "set heading off feedback off\nselect 'IN' from dual;\nexit\n" |
          docker exec -i "$C" sqlplus -s -L "system/Lab_Passw0rd1@localhost:1521/FREE" 2>&1 | grep -o -m1 'IN$\|ORA-[0-9]*' || true)
      echo "SYSTEM_ROOT $o"
      o=$(printf "set heading off feedback off\nalter session set container = FREEPDB1;\nselect 'IN' from dual;\nexit\n" | sys | grep -o -m1 'IN$\|ORA-[0-9]*' || true)
      echo "SYSDBA_SWITCH $o"
      wait)
  printf '%s\n' "$r" | grep -v '^SYS\|^PROCS' | sed 's/^/   /'
  n=$(count_of "$r" CONNECTED)
  [ "$n" -le 60 ] && [ "$n" -ge 40 ] || die "$n got in with SESSIONS = 60"
  f=$(printf '%s\n' "$r" | grep -v '^SYS\|^PROCS' | awk '$2 != "CONNECTED" {print $2}' | sort -u | tr '\n' ' ')
  printf '%s\n' "$r" | grep -q 'ORA-00018' && die "a client saw ORA-00018"
  printf '%s\n' "$r" | grep -v '^SYS\|^PROCS' | awk '$2 != "CONNECTED"' | grep -qv 'ORA-12523\|ORA-28547\|ORA-12516' && die "unexpected client errors: $f"
  ok "$n of 120 got in; the rest failed with $f(no client saw ORA-00018)"
  local p; p=$(printf '%s\n' "$r" | awk '$1 == "PROCS" {print $2}')
  [ "$p" -le 170 ] || die "processes reached $p of 200 under the PDB cap"
  ok "processes while the cap held: $p of 200 (the instance kept its headroom)"
  echo "   ORA-00018 lines added to the alert log by this run: $(( $(alert_count 'ORA-00018') - a0 )) (it isn't written every time; don't rely on it)"
  [ "$(printf '%s\n' "$r" | awk '$1 == "SYSTEM_PDB" {print $2}')" != "IN" ] || die "SYSTEM got into the capped PDB"
  ok "SYSTEM through the listener to the PDB: $(printf '%s\n' "$r" | awk '$1 == "SYSTEM_PDB" {print $2}')"
  [ "$(printf '%s\n' "$r" | awk '$1 == "SYSTEM_ROOT" {print $2}')" = "IN" ] || die "the CDB root wasn't reachable"
  ok "SYSTEM through the listener to the CDB root: still works"
  [ "$(printf '%s\n' "$r" | awk '$1 == "SYSDBA_SWITCH" {print $2}')" = "IN" ] || die "SYSDBA couldn't switch into the PDB"
  ok "a SYSDBA in the root can still ALTER SESSION SET CONTAINER into the capped PDB"
  reset
}

case "${1:-}" in
  up)      cmd_up ;;
  storm)   cmd_storm ;;
  dba)     cmd_dba ;;
  raise)   cmd_raise ;;
  ghosts)  cmd_ghosts ;;
  dcd)     cmd_dcd ;;
  pdbcap)  cmd_pdbcap ;;
  all)     cmd_storm; cmd_dba; cmd_raise; cmd_ghosts; cmd_dcd; cmd_pdbcap
           reset
           echo ">> ALL DRILLS PASSED ($(sys_val "select version_full from v\$instance;"))" ;;
  sql)     docker exec -it "$C" sqlplus / as sysdba ;;
  down)    docker ps -q --filter name='^appsrv' | xargs -r docker kill >/dev/null 2>&1 || true; docker compose down ;;
  destroy) docker ps -q --filter name='^appsrv' | xargs -r docker kill >/dev/null 2>&1 || true; docker compose down -v ;;
  *) sed -n '2,40p' "$0"; exit 1 ;;
esac
