#!/usr/bin/env bash
# Oracle ORA-01034 lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need Docker.
# Companion to the post on ORA-01034 / ORA-27101 ("ORACLE not available" / "shared memory realm does not exist").
#
#   ENV      : the instance is OPEN. A wrong ORACLE_SID (free, not FREE): a password login gets ORA-01034 + ORA-27101,
#              "/ as sysdba" says "Connected to an idle instance", and STARTUP from there fails (ORA-01078). ORACLE_SID
#              unset: ORA-12162. ORACLE_HOME through a symlink: ORA-01034. ORACLE_HOME with a trailing slash: ORA-12547.
#              Every time, the listener connection works.
#   LISTENER : a static SID_LIST entry with SID_NAME typo gives remote clients ORA-01034 while the database is OPEN.
#              With the instance shut down, dynamic services give ORA-12514 and only a static entry gives ORA-01034.
#   STATES   : NOMOUNT (local ORA-01033, remote ORA-12528), MOUNT (ORA-01033), a PDB that didn't reopen after a
#              restart (ORA-01109 through the listener, service still registered), and a STARTUP that fails on a
#              parameter (the reason is on the STARTUP terminal only, not in the alert log; clients get ORA-01034).
#   CRASH    : kill -9 of PMON. New connections keep working for about a minute, then the instance terminates
#              (ORA-00472 in the alert log); no shared memory is left behind and STARTUP is clean.
#
#   ./run.sh up | setup | env | listener | states | crash | all | sql | down | destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-instance-not-available-lab
export LAB_PORT="${LAB_PORT:-1521}"

die() { echo "!! FAIL: $*" >&2; exit 1; }
# run a bash script (stdin) inside the container, with scripts/lib.sh in front of it
ic() { { cat scripts/lib.sh; cat; } | docker exec -i "$C" bash -s; }
sig() { printf '%s\n' "$1" | grep -E "^$2=" | head -1 | cut -d= -f2- | tr -d '\r\n' | sed 's/ *$//'; }
expect() { # name, actual, expected
  [ "$2" = "$3" ] || die "$1: expected $3, got ${2:-nothing}"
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

# Put everything back the way setup left it: original listener.ora, good spfile, instance OPEN, FREEPDB1 open.
ensure_open() {
  local out; out=$(ic <<'E'
[ -f /tmp/lab/listener.ora.orig ] && cp /tmp/lab/listener.ora.orig "$LO" && lsnrctl reload >/dev/null && reregister
if [ "$(inst_status)" != OPEN ]; then
  shutdown_db abort
  startup_db "create spfile from pfile='/tmp/lab/init_good.ora';" >/dev/null
  startup_db startup >/dev/null
fi
sys_q "alter pluggable database freepdb1 open;" >/dev/null
wait_app && echo READY=yes
E
)
  [ "$(sig "$out" READY)" = yes ] || { printf '%s\n' "$out"; die "could not bring the database back to OPEN"; }
}

cmd_setup() {
  wait_healthy
  echo ">> Save listener.ora and a pfile of the good spfile (the drills change both and put them back)."
  echo ">> Create user APP in FREEPDB1 (an application login) and make FREEPDB1 reopen on startup (SAVE STATE)."
  local out; out=$(ic <<'E'
mkdir -p /tmp/lab
[ -f /tmp/lab/listener.ora.orig ] || cp "$LO" /tmp/lab/listener.ora.orig
[ -f /tmp/lab/init_good.ora ] || sys_q "create pfile='/tmp/lab/init_good.ora' from spfile;" >/dev/null
sqlplus -s "/ as sysdba" >/dev/null <<SQL
alter session set container=freepdb1;
whenever sqlerror continue
drop user app cascade;
create user app identified by $UPW;
grant create session to app;
alter session set container=cdb\$root;
alter pluggable database freepdb1 save state;
SQL
echo VERSION=$(sys_q "select version_full from v\$instance;")
echo SID=$ORACLE_SID
echo HOME=$ORACLE_HOME
echo PFILE=$(grep -c . /tmp/lab/init_good.ora)
wait_app && echo APP=UP
E
)
  printf '   Oracle %s, ORACLE_SID=%s, ORACLE_HOME=%s\n' "$(sig "$out" VERSION)" "$(sig "$out" SID)" "$(sig "$out" HOME)"
  expect "APP login through the listener" "$(sig "$out" APP)" UP
  [ "$(sig "$out" PFILE)" -gt 5 ] || die "the saved pfile looks empty"
  echo ">> Setup complete."
}

cmd_env() {
  ensure_open
  echo ">> The instance is OPEN. The same server, the same OS user, different environments:"
  local out; out=$(ic <<'E'
echo STATUS=$(inst_status)
echo LSNR=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
echo OK_SYS=$(probe "system/$PW")
export ORACLE_SID=free
echo SID_SYS=$(probe "system/$PW")
echo SID_SYSDBA=$(local_sysdba_banner)
echo SID_ERR=$(errtext "system/$PW" | tr '\n' '|')
echo SID_INFO=$(addinfo "system/$PW")
echo SID_STARTUP=$(startup_db startup | grep -oE "ORA-[0-9]{5}|LRM-[0-9]{5}" | paste -sd' ')
export ORACLE_SID=FREE
echo AFTER_STARTUP=$(inst_status)
echo UNSET=$(env -u ORACLE_SID bash -c "$(declare -f probe); probe system/$PW")
echo SHM=$(shm_keys)
ln -sfn "$ORACLE_HOME" /tmp/lab/ohlink
echo LINK_SYS=$(ORACLE_HOME=/tmp/lab/ohlink probe "system/$PW")
echo LINK_SYSDBA=$(ORACLE_HOME=/tmp/lab/ohlink local_sysdba_banner)
echo LINK_INFO=$(ORACLE_HOME=/tmp/lab/ohlink addinfo "system/$PW")
echo LINK_STARTUP=$(ORACLE_HOME=/tmp/lab/ohlink startup_db startup | grep -oE "ORA-[0-9]{5}" | paste -sd' ')
echo LINK_AFTER=$(inst_status)
echo DSLASH_SYS=$(ORACLE_HOME=/opt/oracle/product/26ai//dbhomeFree probe "system/$PW")
echo DSLASH_SYSDBA=$(ORACLE_HOME=/opt/oracle/product/26ai//dbhomeFree local_sysdba_banner)
echo SLASH_SYS=$(ORACLE_HOME=$ORACLE_HOME/ probe "system/$PW")
echo SLASH_SYSDBA=$(ORACLE_HOME=$ORACLE_HOME/ probe "/ as sysdba")
echo SHM_END=$(shm_keys)
P=$(pid_of db_pmon_FREE); echo PMON_ENV=$(tr '\0' '\n' < /proc/$P/environ | grep -E '^ORACLE_(SID|HOME)=' | paste -sd' ')
echo ORATAB=$(grep -v '^#' /etc/oratab | sed '/^$/d' | head -1)
echo LSNR_END=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
E
)
  printf '   instance status: %s; app through the listener: %s; system with the right environment: %s\n' \
    "$(sig "$out" STATUS)" "$(sig "$out" LSNR)" "$(sig "$out" OK_SYS)"
  expect "instance status" "$(sig "$out" STATUS)" OPEN
  expect "listener control" "$(sig "$out" LSNR)" UP
  expect "right environment" "$(sig "$out" OK_SYS)" UP
  echo "   ORACLE_SID=free (the instance is FREE):"
  echo "     system/...      :"; sig "$out" SID_ERR | tr '|' '\n' | sed '/^$/d; s/^/       /'
  printf '     / as sysdba     : %s\n' "$(sig "$out" SID_SYSDBA)"
  printf '     STARTUP there   : %s -> the real instance is still %s\n' "$(sig "$out" SID_STARTUP)" "$(sig "$out" AFTER_STARTUP)"
  expect "wrong SID, password login" "$(sig "$out" SID_SYS)" ORA-01034
  sig "$out" SID_ERR | grep -q "ORA-27101: shared memory realm does not exist" || die "expected ORA-27101 under ORA-01034"
  expect "wrong SID, / as sysdba" "$(sig "$out" SID_SYSDBA)" "Connected to an idle instance"
  sig "$out" SID_STARTUP | grep -q ORA-01078 || die "expected STARTUP under the wrong SID to fail with ORA-01078"
  expect "real instance after that STARTUP" "$(sig "$out" AFTER_STARTUP)" OPEN
  printf '   ORACLE_SID unset            : %s\n' "$(sig "$out" UNSET)"
  expect "ORACLE_SID unset" "$(sig "$out" UNSET)" ORA-12162
  printf '   ORACLE_HOME via a symlink   : system %s, / as sysdba "%s"\n' "$(sig "$out" LINK_SYS)" "$(sig "$out" LINK_SYSDBA)"
  expect "symlinked ORACLE_HOME" "$(sig "$out" LINK_SYS)" ORA-01034
  expect "symlinked ORACLE_HOME, / as sysdba" "$(sig "$out" LINK_SYSDBA)" "Connected to an idle instance"
  printf '     STARTUP there (right SID, right spfile): %s -> the real instance is still %s, shared memory keys %s -> %s\n' \
    "$(sig "$out" LINK_STARTUP)" "$(sig "$out" LINK_AFTER)" "$(sig "$out" SHM)" "$(sig "$out" SHM_END)"
  sig "$out" LINK_STARTUP | grep -q ORA-00442 || die "expected STARTUP from the symlinked home to be refused with ORA-00442 (Free: one instance)"
  expect "real instance after the symlinked STARTUP" "$(sig "$out" LINK_AFTER)" OPEN
  expect "shared memory keys unchanged" "$(sig "$out" SHM_END)" "$(sig "$out" SHM)"
  printf '   ORACLE_HOME with // inside   : system %s, / as sysdba "%s"\n' "$(sig "$out" DSLASH_SYS)" "$(sig "$out" DSLASH_SYSDBA)"
  expect "double-slash ORACLE_HOME" "$(sig "$out" DSLASH_SYS)" ORA-01034
  expect "double-slash ORACLE_HOME, / as sysdba" "$(sig "$out" DSLASH_SYSDBA)" "Connected to an idle instance"
  printf '   ORACLE_HOME with a trailing /: system %s, / as sysdba %s\n' "$(sig "$out" SLASH_SYS)" "$(sig "$out" SLASH_SYSDBA)"
  expect "trailing-slash ORACLE_HOME" "$(sig "$out" SLASH_SYS)" ORA-12547
  expect "trailing-slash ORACLE_HOME, / as sysdba" "$(sig "$out" SLASH_SYSDBA)" ORA-12547
  printf '   "Additional information" number: wrong SID %s, symlinked home %s; shared memory keys in use: %s\n' \
    "$(sig "$out" SID_INFO)" "$(sig "$out" LINK_INFO)" "$(sig "$out" SHM)"
  [ "$(sig "$out" SID_INFO)" != "$(sig "$out" LINK_INFO)" ] || die "expected the number to differ between the two wrong environments"
  printf '   what the running instance was started with: pmon environment %s; /etc/oratab %s\n' "$(sig "$out" PMON_ENV)" "$(sig "$out" ORATAB)"
  sig "$out" PMON_ENV | grep -q "ORACLE_SID=FREE ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree" || die "expected the pmon environment to show the real SID and home"
  expect "listener at the end" "$(sig "$out" LSNR_END)" UP
}

cmd_listener() {
  ensure_open
  echo ">> A static SID_LIST entry (service FREE_STATIC) with SID_NAME = free, while the database is OPEN:"
  local out; out=$(ic <<'E'
add_static() {
  cp /tmp/lab/listener.ora.orig "$LO"
  printf '\nSID_LIST_LISTENER =\n  (SID_LIST =\n    (SID_DESC = (GLOBAL_DBNAME = FREE_STATIC)(ORACLE_HOME = %s)(SID_NAME = %s))\n  )\n' "$ORACLE_HOME" "$1" >> "$LO"
  lsnrctl reload >/dev/null
  reregister
}
add_static free
echo TYPO_STATIC=$(probe "system/$PW@//localhost:1521/FREE_STATIC")
echo TYPO_DYNAMIC=$(probe "system/$PW@//localhost:1521/FREE")
echo TYPO_STATUS=$(lsnrctl status | grep -A1 'Service "FREE_STATIC"' | grep -oE 'status [A-Z]+')
add_static FREE
echo GOOD_STATIC=$(probe "system/$PW@//localhost:1521/FREE_STATIC")
shutdown_db immediate
echo DOWN_STATUS=$(inst_status)
echo DOWN_APP=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
echo DOWN_DYNAMIC=$(probe "system/$PW@//localhost:1521/FREE")
echo DOWN_DYN_SYSDBA=$(probe "sys/$PW@//localhost:1521/FREE as sysdba")
echo DOWN_STATIC=$(probe "system/$PW@//localhost:1521/FREE_STATIC")
echo DOWN_STATIC_SYSDBA=$(probe "sys/$PW@//localhost:1521/FREE_STATIC as sysdba")
echo DOWN_LOCAL=$(probe "system/$PW")
echo DOWN_SERVICES=$(lsnrctl status | grep -oE 'Service "[A-Za-z0-9_]+"' | tr '\n' ' ')
E
)
  printf '   FREE_STATIC (SID typo): %s   dynamic service FREE: %s   listener shows FREE_STATIC with %s\n' \
    "$(sig "$out" TYPO_STATIC)" "$(sig "$out" TYPO_DYNAMIC)" "$(sig "$out" TYPO_STATUS)"
  expect "static entry with SID typo" "$(sig "$out" TYPO_STATIC)" ORA-01034
  expect "dynamic service next to it" "$(sig "$out" TYPO_DYNAMIC)" UP
  printf '   FREE_STATIC (SID fixed): %s\n' "$(sig "$out" GOOD_STATIC)"
  expect "fixed static entry" "$(sig "$out" GOOD_STATIC)" UP
  echo ">> SHUTDOWN IMMEDIATE. What each kind of client gets now:"
  printf '   app -> FREEPDB1: %s   system -> FREE: %s   sys as sysdba -> FREE: %s\n' \
    "$(sig "$out" DOWN_APP)" "$(sig "$out" DOWN_DYNAMIC)" "$(sig "$out" DOWN_DYN_SYSDBA)"
  printf '   system -> FREE_STATIC: %s   sys as sysdba -> FREE_STATIC: %s   local system: %s\n' \
    "$(sig "$out" DOWN_STATIC)" "$(sig "$out" DOWN_STATIC_SYSDBA)" "$(sig "$out" DOWN_LOCAL)"
  printf '   services the listener still knows: %s\n' "$(sig "$out" DOWN_SERVICES)"
  expect "instance down" "$(sig "$out" DOWN_STATUS)" ORA-01034
  expect "app via dynamic service, instance down" "$(sig "$out" DOWN_APP)" ORA-12514
  expect "sysdba via dynamic service, instance down" "$(sig "$out" DOWN_DYN_SYSDBA)" ORA-12514
  expect "static entry, instance down" "$(sig "$out" DOWN_STATIC)" ORA-01034
  expect "sysdba via static entry, instance down" "$(sig "$out" DOWN_STATIC_SYSDBA)" IDLE
  expect "local, instance down" "$(sig "$out" DOWN_LOCAL)" ORA-01034
  ensure_open
}

cmd_states() {
  ensure_open
  echo ">> Each startup state, from inside the server and through the listener:"
  local out; out=$(ic <<'E'
row() { echo "$1=$(probe "system/$PW")|$(probe "system/$PW@//localhost:1521/FREE")|$(probe "app/$UPW@//localhost:1521/FREEPDB1")|$(probe "sys/$PW@//localhost:1521/FREE as sysdba")|$(lsnrctl status | grep -A1 'Service "FREE"' | grep -oE 'status [A-Z]+')"; }
cp /tmp/lab/listener.ora.orig "$LO"
printf '\nSID_LIST_LISTENER =\n  (SID_LIST =\n    (SID_DESC = (GLOBAL_DBNAME = FREE_STATIC)(ORACLE_HOME = %s)(SID_NAME = FREE))\n  )\n' "$ORACLE_HOME" >> "$LO"
lsnrctl reload >/dev/null; reregister
shutdown_db immediate
startup_db "startup nomount" >/dev/null
for i in $(seq 1 40); do lsnrctl status | grep -A1 'Service "FREE"' | grep -q BLOCKED && break; sleep 3; done
row NOMOUNT
echo NOMOUNT_STATIC_SYSDBA=$(probe "sys/$PW@//localhost:1521/FREE_STATIC as sysdba")
sys_q "alter database mount;" >/dev/null
for i in $(seq 1 40); do lsnrctl status | grep -A1 'Service "FREE"' | grep -q READY && break; sleep 3; done
row MOUNT
cp /tmp/lab/listener.ora.orig "$LO"; lsnrctl reload >/dev/null
sys_q "alter database open;" >/dev/null
wait_app; row OPEN
# a PDB that doesn't come back after a restart
sys_q "alter pluggable database freepdb1 discard state;" >/dev/null
shutdown_db immediate; startup_db startup >/dev/null
for i in $(seq 1 40); do lsnrctl status | grep -q 'Service "freepdb1"' && [ "$(probe "app/$UPW@//localhost:1521/FREEPDB1")" != ORA-12514 ] && break; sleep 3; done
echo PDB_MODE=$(sys_q "select open_mode from v\$pdbs where name = 'FREEPDB1';")
echo PDB_APP=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
echo PDB_SERVICE=$(lsnrctl status | grep -c 'Service "freepdb1"')
echo PDB_LOCAL=$(sys_q "alter session set container=freepdb1;
select count(*) from dba_users;" | grep -oE "ORA-[0-9]{5}" | head -1)
sys_q "alter pluggable database freepdb1 open;
alter pluggable database freepdb1 save state;" >/dev/null
wait_app; echo PDB_FIXED=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
# a STARTUP that fails on a parameter
before=$(wc -l < "$ALERT")
sys_q "alter system set memory_max_target=1500M scope=spfile;
alter system set memory_target=1500M scope=spfile;" >/dev/null
shutdown_db immediate
echo BAD_STARTUP=$(startup_db startup | grep -oE "ORA-[0-9]{5}" | tr '\n' ' ')
echo BAD_LOCAL=$(probe "system/$PW")
echo BAD_REMOTE=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
echo BAD_ALERT=$(tail -n +$((before + 1)) "$ALERT" | grep -cE "ORA-00838|ORA-01078|MEMORY_TARGET" || true)
echo BAD_ALERT_LAST=$(tail -n +$((before + 1)) "$ALERT" | grep -vE '^[0-9]{4}-' | tail -1)
# repair: spfile from the pfile saved at setup
startup_db "create spfile from pfile='/tmp/lab/init_good.ora';" >/dev/null
startup_db startup >/dev/null; wait_app
echo REPAIRED=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
E
)
  printf '   %-8s %-12s %-14s %-16s %-17s %s\n' state "local system" "remote FREE" "app -> FREEPDB1" "sysdba -> FREE" "listener"
  local s; for s in NOMOUNT MOUNT OPEN; do
    IFS='|' read -r a b c d e <<<"$(sig "$out" $s)"; printf '   %-8s %-12s %-14s %-16s %-17s %s\n' "$s" "$a" "$b" "$c" "$d" "$e"
  done
  expect "NOMOUNT" "$(sig "$out" NOMOUNT | cut -d'|' -f1-4)" "ORA-01033|ORA-12528|ORA-12514|ORA-12528"
  expect "MOUNT" "$(sig "$out" MOUNT | cut -d'|' -f1-4)" "ORA-01033|ORA-01033|ORA-12514|UP"
  printf '   NOMOUNT, sys as sysdba through a static entry (FREE_STATIC): %s\n' "$(sig "$out" NOMOUNT_STATIC_SYSDBA)"
  expect "NOMOUNT sysdba via static entry" "$(sig "$out" NOMOUNT_STATIC_SYSDBA)" UP
  expect "OPEN" "$(sig "$out" OPEN | cut -d'|' -f1-4)" "UP|UP|UP|UP"
  echo ">> FREEPDB1 without SAVE STATE, after a restart of the instance:"
  printf '   FREEPDB1 is %s; service freepdb1 registered: %s; app login: %s; local query in the PDB: %s\n' \
    "$(sig "$out" PDB_MODE)" "$( [ "$(sig "$out" PDB_SERVICE)" -ge 1 ] && echo yes || echo no)" "$(sig "$out" PDB_APP)" "$(sig "$out" PDB_LOCAL)"
  printf '   after OPEN + SAVE STATE: %s\n' "$(sig "$out" PDB_FIXED)"
  expect "PDB mode after restart" "$(sig "$out" PDB_MODE)" MOUNTED
  expect "app login, PDB mounted" "$(sig "$out" PDB_APP)" ORA-01109
  expect "local query, PDB mounted" "$(sig "$out" PDB_LOCAL)" ORA-01219
  expect "app login, PDB opened" "$(sig "$out" PDB_FIXED)" UP
  echo ">> MEMORY_TARGET = 1500M in the spfile, then STARTUP:"
  printf '   STARTUP prints: %s\n   local login: %s   app login: %s\n   alert log lines about it: %s (last line written: "%s")\n' \
    "$(sig "$out" BAD_STARTUP)" "$(sig "$out" BAD_LOCAL)" "$(sig "$out" BAD_REMOTE)" "$(sig "$out" BAD_ALERT)" "$(sig "$out" BAD_ALERT_LAST)"
  sig "$out" BAD_STARTUP | grep -q ORA-00838 || die "expected STARTUP to fail with ORA-00838"
  expect "local login after failed startup" "$(sig "$out" BAD_LOCAL)" ORA-01034
  expect "app login after failed startup" "$(sig "$out" BAD_REMOTE)" ORA-12514
  expect "alert log lines about the failed startup" "$(sig "$out" BAD_ALERT)" 0
  printf '   after CREATE SPFILE FROM PFILE (saved at setup) + STARTUP: %s\n' "$(sig "$out" REPAIRED)"
  expect "after repair" "$(sig "$out" REPAIRED)" UP
}

cmd_crash() {
  ensure_open
  echo ">> kill -9 of PMON (by PID, inside the container), then a login attempt every 3 seconds:"
  local out; out=$(ic <<'E'
P=$(pid_of db_pmon_FREE); [ -n "$P" ] || P=$(pid_of ora_pmon_FREE)
echo PMON=$P
echo SHM_BEFORE=$(shm_keys)
before=$(wc -l < "$ALERT")
t0=$(date +%s); kill -9 "$P"
last_up=0
while :; do
  l=$(probe "system/$PW"); r=$(probe "app/$UPW@//localhost:1521/FREEPDB1"); t=$(( $(date +%s) - t0 ))
  [ "$l" = UP ] && last_up=$t
  if [ "$l" != UP ] && [ "$r" != UP ]; then echo FIRST_FAIL=$t; sleep 5; echo FAIL_LOCAL=$(probe "system/$PW"); echo FAIL_REMOTE=$(probe "app/$UPW@//localhost:1521/FREEPDB1"); break; fi
  [ $t -gt 300 ] && { echo FIRST_FAIL=timeout; break; }
  sleep 3
done
echo LAST_UP=$last_up
sleep 5
echo ALERT=$(tail -n +$((before + 1)) "$ALERT" | grep -oE "[A-Z0-9]+ \(ospid: [0-9]+\): terminating the instance due to ORA error 472" | head -1)
echo SHM_AFTER=$(shm_keys)
echo SYSRESV=$(sysresv 2>&1 | grep -oE "No shared memory segments used|Oracle Instance not alive" | tr '\n' ';')
startup_db startup >/dev/null; wait_app
echo RESTART=$(probe "app/$UPW@//localhost:1521/FREEPDB1")
E
)
  printf '   PMON pid %s killed. Logins still worked %s s later; the first failure came at %s s; 5 s later: local %s, app %s\n' \
    "$(sig "$out" PMON)" "$(sig "$out" LAST_UP)" "$(sig "$out" FIRST_FAIL)" "$(sig "$out" FAIL_LOCAL)" "$(sig "$out" FAIL_REMOTE)"
  printf '   alert log: %s\n' "$(sig "$out" ALERT)"
  printf '   shared memory keys before: %s; after: %s; sysresv: %s\n' "$(sig "$out" SHM_BEFORE)" "$(sig "$out" SHM_AFTER)" "$(sig "$out" SYSRESV)"
  printf '   STARTUP, then app login: %s\n' "$(sig "$out" RESTART)"
  [ "$(sig "$out" FIRST_FAIL)" != timeout ] || die "the instance didn't go down within 300 s of killing PMON"
  [ "$(sig "$out" LAST_UP)" -ge 10 ] || die "expected logins to keep working for a while after PMON died"
  expect "local login after the crash" "$(sig "$out" FAIL_LOCAL)" ORA-01034
  expect "app login after the crash" "$(sig "$out" FAIL_REMOTE)" ORA-12514
  sig "$out" ALERT | grep -q "terminating the instance due to ORA error 472" || die "expected the ORA error 472 line in the alert log"
  [ -n "$(sig "$out" SHM_BEFORE)" ] || die "expected shared memory keys while the instance was up"
  [ -z "$(sig "$out" SHM_AFTER)" ] || die "expected no shared memory left after the crash"
  expect "restart after the crash" "$(sig "$out" RESTART)" UP
}

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  env) cmd_env ;;
  listener) cmd_listener ;;
  states) cmd_states ;;
  crash) cmd_crash ;;
  all) cmd_setup; cmd_env; cmd_listener; cmd_states; cmd_crash; echo ">> All checks passed." ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,18p' "$0"; exit 1 ;;
esac
