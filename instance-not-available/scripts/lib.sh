# Helpers that run INSIDE the container (run.sh prepends this file to every in-container script).
# Each connection test prints one word: UP (the query ran), IDLE (SQL*Plus said "Connected to an idle instance"),
# or the first ORA- code it got.
cd /tmp
PW=Lab_Passw0rd1
UPW=User_Passw0rd1
ALERT=/opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log
LO=$ORACLE_HOME/network/admin/listener.ora

# probe <connect string>   e.g. probe "system/$PW"   probe "/ as sysdba"   probe "app/$UPW@//localhost:1521/FREEPDB1"
probe() {
  local out
  out=$(sqlplus -L "$1" <<<"select 'U'||'P' x from dual;" 2>&1)
  if grep -q "idle instance" <<<"$out"; then echo IDLE; return; fi
  grep -oE "^UP|ORA-[0-9]{5}" <<<"$out" | head -1
}
# the whole error text of a failed connection, one line per ORA-/Linux/Additional line
errtext() { sqlplus -L "$1" <<<"exit" 2>&1 | grep -E "^(ORA-|Linux|Additional)" | sed 's/ *$//'; }
# second "Additional information:" number (tracks the shared memory key the client looked for)
addinfo() { errtext "$1" | grep '^Additional' | tail -1 | awk '{print $3}'; }
local_sysdba_banner() { sqlplus -L "/ as sysdba" <<<"exit" 2>&1 | grep -oE "Connected to an idle instance|Connected to:" | head -1; }
sys_q() { sqlplus -s "/ as sysdba" <<<"set heading off feedback off pages 0
$1" 2>&1 | sed '/^$/d'; }
inst_status() { sys_q "select status from v\$instance;" | grep -oE "OPEN|MOUNTED|STARTED|ORA-[0-9]{5}" | head -1; }
startup_db() { sqlplus -s "/ as sysdba" <<<"${1:-startup}" 2>&1 | sed '/^$/d'; }
shutdown_db() { sqlplus -s "/ as sysdba" <<<"shutdown ${1:-immediate}" >/dev/null 2>&1; }
# wait until the app can log in to FREEPDB1 through the listener (registration takes a few seconds after OPEN)
wait_app() {
  for i in $(seq 1 60); do [ "$(probe "app/$UPW@//localhost:1521/FREEPDB1")" = UP ] && return 0; sleep 2; done
  return 1
}
pid_of() { for p in /proc/[0-9]*; do [ "$( { tr '\0' ' ' < "$p/cmdline"; } 2>/dev/null | awk '{print $1}')" = "$1" ] && echo "${p#/proc/}"; done | head -1; }
# shared memory keys (decimal) of the running instance, from the kernel, not from sysresv (ipcs isn't in the image)
shm_keys() { awk 'NR>1 && $1 != 0 {print $1}' /proc/sysvipc/shm | tr '\n' ' ' | sed 's/ $//'; }
# after lsnrctl reload the listener forgets dynamic registrations until LREG registers again; force it
reregister() { [ "$(inst_status)" = OPEN ] && sys_q "alter system register;" >/dev/null; sleep 2; }
