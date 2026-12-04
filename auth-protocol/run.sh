#!/usr/bin/env bash
# Auth-protocol lab — driver. ORA-28040 / ORA-01017 after moving to Oracle AI Database 26ai Free.
# Everything runs via `docker exec` / `docker run`, so you only need Docker. Four clients log in to the 26ai PDB through
# its listener:
#   SQL*Plus 11.2.0.2   the client in the 11g XE container (the "legacy" service)
#   JDBC 11.2.0.4       ojdbc6, on Java 8
#   SQL*Plus 26ai       the client in the 26ai container itself, through the listener
#   JDBC 19.24          ojdbc8, on Java 8
# Companion to the post on ORA-28040.
#
#   Every drill starts from RESET: no SQLNET.ALLOWED_LOGON_VERSION_* line in the server's sqlnet.ora (default 12), no
#   lab accounts besides APP, no database link.
#
#   DEFAULT  : asserted: all four clients log in; APP has the 11G and 12C password versions.
#   STRICT   : ALLOWED_LOGON_VERSION_SERVER = 12a (no restart). Asserted: both 11.2 clients get ORA-28040, both
#              newer clients log in; ORA-28040 isn't in the unified audit trail (with ORA_LOGON_FAILURES on; a wrong
#              password is), the alert log or the listener log; 8 ORA-28040s don't count toward a 5-attempt lockout;
#              control: back at the default with no password change, all four log in again.
#   VERIFIER : APP2's password is reset while 12a is set (12C only), then the setting goes back to 12. Asserted: the
#              11.2 clients get ORA-01017 with the right password, the newer ones log in; with FAILED_LOGIN_ATTEMPTS 5,
#              the old client locks the account (ORA-28000) and then the newer client is locked out too; a password
#              reset under 12 gives 11G 12C and all four log in.
#   TENG     : asserted: with ALLOWED_LOGON_VERSION_SERVER = 8, a new password still gets only 11G 12C (no 10G); a
#              10G-only hash in IDENTIFIED BY VALUES fails with ORA-02153.
#   LEGACY   : on 11g, LEGACY10 has only a 10G verifier and LEGACY11 has 10G 11G; both log in there. Schema export,
#              import into 26ai. Asserted: ORA-39384 for LEGACY10, which arrives with no password version, EXPIRED &
#              LOCKED (ORA-28000 for every client); LEGACY11 arrives OPEN and all four log in; under 12a the newer
#              clients get ORA-01017 for LEGACY11; a password reset fixes LEGACY10.
#   FIND     : one held session per client. Asserted: V$SESSION_CONNECT_INFO.CLIENT_VERSION shows 11.2.0.2.0 and
#              11.2.0.4.0 for the old ones.
#   DBLINK   : a database link from 26ai to the 11g database. Asserted: it works at the default; with
#              ALLOWED_LOGON_VERSION_CLIENT = 12a in the 26ai sqlnet.ora it fails with ORA-28040.
#
#   ./run.sh up         # start both databases (first run pulls the images and the two JDBC drivers)
#   ./run.sh default | strict | verifier | teng | legacy | find | dblink
#   ./run.sh all        # every drill, about 2 minutes
#   ./run.sh sql        # SQL*Plus as SYSDBA (26ai)
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-auth-protocol-lab
L=ora-auth-protocol-legacy
JAVA=eclipse-temurin:8-jre
JARS=ora-auth-protocol-jars
PW=App_Passw0rd1
export LAB_PORT="${LAB_PORT:-1521}"
SQLNET=/opt/oracle/product/26ai/dbhomeFree/network/admin/sqlnet.ora
OJDBC6_URL=https://repo1.maven.org/maven2/com/oracle/database/jdbc/ojdbc6/11.2.0.4/ojdbc6-11.2.0.4.jar
OJDBC6_SHA=e70213917b5f0d7448072836da07c709930b89dd4b0cc14a1eef814836747900
OJDBC8_URL=https://repo1.maven.org/maven2/com/oracle/database/jdbc/ojdbc8/19.24.0.0/ojdbc8-19.24.0.0.jar
OJDBC8_SHA=301d4f5cca6ece205a528b64daa8dccf767fcd37305bb3269825fcfa0f86a175

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
sys() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "/ as sysdba" 2>&1 || true; }
sys_val() { printf 'set heading off feedback off pages 0 lines 300\n%s\n' "$1" | sys | sed 's/^[ \t]*//;s/[ \t\r]*$//' | grep -v '^$' | grep -v '^Session altered' | head -1; }
pdb() { { echo "alter session set container = FREEPDB1;"; cat; } | sys; }
pdb_val() { sys_val "alter session set container = FREEPDB1;
$1"; }
old_sys() { { cat; printf '\nexit\n'; } | docker exec -i "$L" sqlplus -s -L "/ as sysdba" 2>&1 || true; }
net() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$C"; }
first() { grep -o -m1 'CONNECTED\|ORA-[0-9]*' || echo NOTHING; }
pv() { pdb_val "select nvl(password_versions, '(none)') from dba_users where username = upper('$1');" | xargs; }
status() { pdb_val "select account_status from dba_users where username = upper('$1');"; }

# server / client setting in the 26ai sqlnet.ora; an empty value removes it (default 12). New connections only.
set_server() { docker exec "$C" bash -c "sed -i '/ALLOWED_LOGON_VERSION_SERVER/d' $SQLNET; [ -z '$1' ] || echo 'SQLNET.ALLOWED_LOGON_VERSION_SERVER=$1' >> $SQLNET"; }
set_client() { docker exec "$C" bash -c "sed -i '/ALLOWED_LOGON_VERSION_CLIENT/d' $SQLNET; [ -z '$1' ] || echo 'SQLNET.ALLOWED_LOGON_VERSION_CLIENT=$1' >> $SQLNET"; }

# --- the four clients: each prints CONNECTED or the first ORA- error -----------------------------------------------
q_ok="set heading off feedback off
select 'CONNECTED' from dual;"
old_sqlplus() { printf '%s\nexit\n' "$q_ok" | docker exec -i "$L" sqlplus -s -L "$1/$2@//oracle:1521/FREEPDB1" 2>&1 | first || true; }
new_sqlplus() { printf '%s\nexit\n' "$q_ok" | docker exec -i "$C" sqlplus -s -L "$1/$2@//localhost:1521/FREEPDB1" 2>&1 | first || true; }
jdbc() { docker run --rm --network "$(net)" -v "$JARS":/j "$JAVA" jjs -cp "/j/$1" /j/login.js -- \
           "jdbc:oracle:thin:@//oracle:1521/FREEPDB1" "$2" "$3" "${4:-0}" 2>&1 | first || true; }

# matrix <user> <password>: sets R1..R4 and prints them
matrix() {
  R1=$(old_sqlplus "$1" "$2"); R2=$(jdbc ojdbc6.jar "$1" "$2"); R3=$(new_sqlplus "$1" "$2"); R4=$(jdbc ojdbc8.jar "$1" "$2")
  printf '     SQL*Plus 11.2.0.2 : %s\n     JDBC 11.2.0.4     : %s\n     SQL*Plus 26ai     : %s\n     JDBC 19.24        : %s\n' "$R1" "$R2" "$R3" "$R4"
}
# expect <r1> <r2> <r3> <r4>: compare with the last matrix
expect() { [ "$R1 $R2 $R3 $R4" = "$1 $2 $3 $4" ] || die "expected '$1 $2 $3 $4', got '$R1 $R2 $R3 $R4'"; }

jars() {
  docker volume create "$JARS" >/dev/null
  docker run --rm -i -v "$JARS":/j "$JAVA" bash -s -- "$OJDBC6_URL" "$OJDBC6_SHA" "$OJDBC8_URL" "$OJDBC8_SHA" <<'EOF'
set -e
get() { [ -f "/j/$3" ] && echo "$2  /j/$3" | sha256sum -c --quiet 2>/dev/null && return 0
        curl -fsSL -o "/j/$3" "$1"; echo "$2  /j/$3" | sha256sum -c --quiet || { rm -f "/j/$3"; echo "checksum mismatch: $3"; exit 1; }; }
get "$1" "$2" ojdbc6.jar; get "$3" "$4" ojdbc8.jar
cat > /j/login.js <<'JS'
// jjs login.js -- <url> <user> <password> [hold seconds]
var D = Java.type("oracle.jdbc.OracleDriver"), p = new java.util.Properties();
p.setProperty("user", arguments[1]); p.setProperty("password", arguments[2]);
try { var c = new D().connect(arguments[0], p); print("CONNECTED " + c.getMetaData().getDriverVersion());
      if (arguments[3] > 0) java.lang.Thread.sleep(arguments[3] * 1000); c.close();
} catch (e) { print(e.javaException ? e.javaException.getMessage() : e); }
JS
EOF
}

wait_healthy() {
  echo "Waiting for the databases to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then break; fi
    sleep 5
  done
  docker exec "$C" healthcheck.sh >/dev/null 2>&1 || die "timed out waiting for the 26ai database"
  for _ in $(seq 1 90); do
    [ "$(printf "set heading off feedback off\nselect 'UP' from dual;\n" | old_sys | grep -c '^UP')" = 1 ] && { echo "Databases are ready."; return 0; }
    sleep 5
  done
  die "timed out waiting for the 11g database"
}

reset() {
  set_server ""; set_client ""
  pdb >/dev/null <<'EOF'
begin
  for u in (select username from dba_users where username in ('APP2','P8','LEGACY10','LEGACY11')) loop
    execute immediate 'drop user ' || u.username || ' cascade';
  end loop;
end;
/
drop profile app_prof cascade;
EOF
  docker exec "$C" sqlplus -s -L "system/Lab_Passw0rd1@//localhost:1521/FREEPDB1" <<<"drop database link old11;" >/dev/null 2>&1 || true
  [ "$(pv app)" = "11G 12C" ] || pdb >/dev/null <<<"alter user app identified by $PW account unlock;"
}

cmd_up() {
  docker compose up -d; jars; wait_healthy
  pdb >/dev/null <<<"audit policy ora_logon_failures;"
  reset
}

cmd_default() {
  reset
  echo "== DEFAULT: no ALLOWED_LOGON_VERSION_SERVER in sqlnet.ora (default 12); APP logs in from each client"
  matrix app "$PW"; expect CONNECTED CONNECTED CONNECTED CONNECTED
  ok "all four clients log in, including the 11.2.0.2 SQL*Plus and the 11.2.0.4 JDBC driver"
  [ "$(pv app)" = "11G 12C" ] || die "APP has $(pv app)"
  ok "APP's password versions: $(pv app)"
}

cmd_strict() {
  reset
  echo "== STRICT: SQLNET.ALLOWED_LOGON_VERSION_SERVER = 12a (sqlnet.ora edited, no restart)"
  pdb >/dev/null <<EOF
create profile app_prof limit failed_login_attempts 5 password_lock_time 1;
create user app2 identified by $PW profile app_prof;
grant create session to app2;
EOF
  local t0 a0 l0; t0=$(sys_val "select to_char(systimestamp, 'YYYY-MM-DD HH24:MI:SS.FF') from dual;")
  a0=$(docker exec "$C" bash -c "grep -c 28040 /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log || true")
  l0=$(docker exec "$C" bash -c "cat /opt/oracle/diag/tnslsnr/*/listener/trace/listener.log | grep -c 28040 || true")
  set_server 12a
  matrix app "$PW"; expect ORA-28040 ORA-28040 CONNECTED CONNECTED
  ok "the 11.2 clients get ORA-28040; SQL*Plus 26ai and JDBC 19.24 log in"
  echo "   the message on 26ai: $(docker exec "$C" bash -c '$ORACLE_HOME/bin/oerr ora 28040' | head -1 | cut -d'"' -f2)"
  local w; w=$(new_sqlplus app Wrong_Passw0rd9)
  [ "$w" = ORA-01017 ] || die "a wrong password gave $w"
  sleep 2
  local n28 n17; n28=$(sys_val "select count(*) from cdb_unified_audit_trail where return_code = 28040 and event_timestamp > to_timestamp('$t0', 'YYYY-MM-DD HH24:MI:SS.FF');")
  n17=$(sys_val "select count(*) from cdb_unified_audit_trail where return_code = 1017 and event_timestamp > to_timestamp('$t0', 'YYYY-MM-DD HH24:MI:SS.FF');")
  [ "$n28" = 0 ] && [ "$n17" -ge 1 ] || die "audit rows: ORA-28040 $n28, ORA-01017 $n17"
  ok "unified audit (ORA_LOGON_FAILURES on): $n17 row(s) for the wrong password, $n28 for the ORA-28040s"
  local a1 l1; a1=$(docker exec "$C" bash -c "grep -c 28040 /opt/oracle/diag/rdbms/free/FREE/trace/alert_FREE.log || true")
  l1=$(docker exec "$C" bash -c "cat /opt/oracle/diag/tnslsnr/*/listener/trace/listener.log | grep -c 28040 || true")
  [ "$a1" = "$a0" ] && [ "$l1" = "$l0" ] || die "ORA-28040 showed up in the alert log or the listener log"
  ok "no ORA-28040 in the alert log or the listener log either"
  local r; r=$(for _ in $(seq 1 8); do old_sqlplus app2 "$PW"; done | sort | uniq -c | xargs)
  [ "$r" = "8 ORA-28040" ] || die "8 attempts gave: $r"
  local lc; lc=$(pdb_val "select lcount from sys.user\$ where name = 'APP2';")
  [ "$lc" = 0 ] && [ "$(status app2)" = OPEN ] || die "APP2 is $(status app2), lcount $lc"
  ok "8 ORA-28040s against APP2 (FAILED_LOGIN_ATTEMPTS 5): failed-login count $lc, account $(status app2)"
  set_server ""
  matrix app "$PW"; expect CONNECTED CONNECTED CONNECTED CONNECTED
  ok "control: back at the default with no password change in between, all four log in as APP again"
}

cmd_verifier() {
  reset
  echo "== VERIFIER: APP2's password is reset while 12a is set, then the setting goes back to the default"
  pdb_val "select count(*) from dba_users where username = 'APP2';" | grep -q 1 || pdb >/dev/null <<EOF
create profile app_prof limit failed_login_attempts 5 password_lock_time 1;
create user app2 identified by $PW profile app_prof;
grant create session to app2;
EOF
  set_server 12a
  pdb >/dev/null <<<"alter user app2 identified by $PW;"
  [ "$(pv app2)" = "12C" ] || die "APP2 has $(pv app2) after a reset under 12a"
  ok "password reset under 12a: APP2's password versions are now $(pv app2)"
  set_server ""
  matrix app2 "$PW"; expect ORA-01017 ORA-01017 CONNECTED CONNECTED
  ok "back at the default, the 11.2 clients get ORA-01017 with the right password; the newer ones log in"
  pdb >/dev/null <<<"alter user app2 account unlock;"
  local r; r=$(for _ in $(seq 1 6); do old_sqlplus app2 "$PW"; done | tr '\n' ' ')
  echo "   the old SQL*Plus tries 6 times (right password, FAILED_LOGIN_ATTEMPTS 5): $r"
  [ "$(echo "$r" | grep -o ORA-01017 | wc -l)" = 5 ] && echo "$r" | grep -q 'ORA-28000 $' || die "unexpected: $r"
  local n; n=$(new_sqlplus app2 "$PW")
  [ "$n" = ORA-28000 ] || die "SQL*Plus 26ai got $n"
  ok "APP2 is $(status app2); SQL*Plus 26ai, with the right password, now gets $n too"
  pdb >/dev/null <<<"alter user app2 identified by $PW account unlock;"
  [ "$(pv app2)" = "11G 12C" ] || die "APP2 has $(pv app2) after a reset under 12"
  matrix app2 "$PW"; expect CONNECTED CONNECTED CONNECTED CONNECTED
  ok "a password reset under the default gives $(pv app2), and all four log in"
  reset
}

cmd_teng() {
  reset
  echo "== TENG: ALLOWED_LOGON_VERSION_SERVER = 8, the value older guides suggest"
  set_server 8
  pdb >/dev/null <<<"create user p8 identified by $PW;"
  [ "$(pv p8)" = "11G 12C" ] || die "P8 has $(pv p8)"
  ok "a password set under 8 gets $(pv p8): no 10G password version"
  local e; e=$(pdb <<<"alter user p8 identified by values '896E7EA0DE0B20B3';" | first || true)
  [ "$e" = ORA-02153 ] || die "a 10G-only hash gave $e"
  ok "a 10G-only hash in IDENTIFIED BY VALUES: $e"
  reset
}

cmd_legacy() {
  reset
  echo "== LEGACY: two accounts from an 11g database, exported with Data Pump and imported into 26ai"
  old_sys >/dev/null <<EOF
alter system set sec_case_sensitive_logon = false;
begin
  for u in (select username from dba_users where username in ('LEGACY10','LEGACY11')) loop
    execute immediate 'drop user ' || u.username || ' cascade';
  end loop;
end;
/
create user legacy10 identified by $PW;
create user legacy11 identified by $PW;
grant create session to legacy10, legacy11;
create or replace directory dp as '/tmp';
EOF
  local h; h=$(printf "set heading off feedback off pages 0\nselect password from sys.user\$ where name = 'LEGACY10';\n" | old_sys | tr -d ' \r\n')
  old_sys >/dev/null <<<"alter user legacy10 identified by values '$h';"
  local v10 v11; v10=$(printf "set heading off feedback off pages 0\nselect password_versions from dba_users where username = 'LEGACY10';\n" | old_sys | xargs)
  v11=$(printf "set heading off feedback off pages 0\nselect password_versions from dba_users where username = 'LEGACY11';\n" | old_sys | xargs)
  [ "$v10" = 10G ] && [ "$v11" = "10G 11G" ] || die "on 11g: LEGACY10 $v10, LEGACY11 $v11"
  local o10 o11; o10=$(printf '%s\nexit\n' "$q_ok" | docker exec -i "$L" sqlplus -s -L "legacy10/$PW@//localhost:1521/XE" | first)
  o11=$(printf '%s\nexit\n' "$q_ok" | docker exec -i "$L" sqlplus -s -L "legacy11/$PW@//localhost:1521/XE" | first)
  [ "$o10 $o11" = "CONNECTED CONNECTED" ] || die "on 11g: $o10 $o11"
  ok "on 11g: LEGACY10 has $v10 only, LEGACY11 has $v11; both log in there"
  docker exec "$L" bash -c 'rm -f /tmp/legacy.dmp; expdp \"/ as sysdba\" schemas=LEGACY10,LEGACY11 directory=dp dumpfile=legacy.dmp logfile=exp.log >/dev/null 2>&1'
  docker exec "$L" cat /tmp/legacy.dmp | docker exec -i "$C" bash -c 'cat > /tmp/legacy.dmp'
  pdb >/dev/null <<<"create or replace directory mig as '/tmp';"
  local imp; imp=$(docker exec "$C" bash -c 'impdp system/Lab_Passw0rd1@//localhost:1521/FREEPDB1 directory=mig dumpfile=legacy.dmp logfile=imp.log 2>&1' | grep -E 'ORA-|^Job' || true)
  echo "$imp" | sed 's/^/   impdp: /'
  echo "$imp" | grep -q 'ORA-39384.*LEGACY10' || die "no ORA-39384 for LEGACY10"
  [ "$(pv legacy10)" = "(none)" ] && [ "$(status legacy10)" = "EXPIRED & LOCKED" ] || die "LEGACY10: $(pv legacy10), $(status legacy10)"
  ok "LEGACY10 arrives with no password version, $(status legacy10)"
  matrix legacy10 "$PW"; expect ORA-28000 ORA-28000 ORA-28000 ORA-28000
  ok "every client gets ORA-28000 for LEGACY10"
  [ "$(status legacy11)" = OPEN ] || die "LEGACY11 is $(status legacy11)"
  matrix legacy11 "$PW"; expect CONNECTED CONNECTED CONNECTED CONNECTED
  ok "LEGACY11 arrives OPEN with $(pv legacy11), and all four log in"
  echo "   accounts a 12a setting would lock out (no 12C password version):"
  pdb <<'EOF' | grep -v -e '^$' -e altered | sed 's/^/     /'
set heading off feedback off pages 0
select rpad(username, 12) || nvl(password_versions, '(none)') from dba_users
 where oracle_maintained = 'N' and (password_versions is null or password_versions not like '%12C%') order by 1;
EOF
  set_server 12a
  matrix legacy11 "$PW"; expect ORA-28040 ORA-28040 ORA-01017 ORA-01017
  ok "under 12a, the newer clients get ORA-01017 for LEGACY11 with the right password (no 12C version)"
  set_server ""
  pdb >/dev/null <<<"alter user legacy10 identified by $PW account unlock;"
  matrix legacy10 "$PW"; expect CONNECTED CONNECTED CONNECTED CONNECTED
  ok "after a password reset and unlock, LEGACY10 has $(pv legacy10) and all four log in"
  reset
}

cmd_find() {
  reset
  echo "== FIND: which clients are connected, before anyone tightens anything"
  docker exec -d "$L" bash -c "printf 'exec dbms_session.sleep(40)\nexit\n' | sqlplus -s -L app/$PW@//oracle:1521/FREEPDB1 >/dev/null"
  docker exec -d "$C" bash -c "printf 'exec dbms_session.sleep(40)\nexit\n' | sqlplus -s -L app/$PW@//localhost:1521/FREEPDB1 >/dev/null"
  for j in ojdbc6.jar ojdbc8.jar; do
    docker run -d --rm --network "$(net)" -v "$JARS":/j "$JAVA" jjs -cp "/j/$j" /j/login.js -- \
      "jdbc:oracle:thin:@//oracle:1521/FREEPDB1" app "$PW" 40 >/dev/null
  done
  for _ in $(seq 1 30); do
    [ "$(sys_val "select count(*) from v\$session where username = 'APP';")" -ge 4 ] && break; sleep 2
  done
  local out; out=$(sys <<'EOF'
set heading off feedback off pages 0 lines 200 tab off
select distinct rpad(ci.client_version, 16) || rpad(ci.client_driver, 26) || s.program
  from v$session s join v$session_connect_info ci on ci.sid = s.sid and ci.serial# = s.serial#
 where s.username = 'APP' order by 1;
EOF
)
  echo "   CLIENT_VERSION  CLIENT_DRIVER             PROGRAM"
  echo "$out" | grep -v '^$' | sed 's/^/   /'
  echo "$out" | grep -q '^11\.2\.0\.2\.0' && echo "$out" | grep -q '^11\.2\.0\.4\.0' || die "the 11.2 clients aren't visible"
  ok "V\$SESSION_CONNECT_INFO shows the 11.2.0.2 SQL*Plus and the 11.2.0.4 JDBC driver"
  for _ in $(seq 1 30); do
    [ "$(sys_val "select count(*) from v\$session where username = 'APP';")" = 0 ] && break; sleep 2
  done
}

link_result() { local o; o=$(cat); echo "$o" | grep -o -m1 'ORA-[0-9]*' || echo "$o" | grep -m1 '^LINK'; }

cmd_dblink() {
  reset
  echo "== DBLINK: a database link from the 26ai PDB to the 11g database"
  local s='system/Lab_Passw0rd1@//localhost:1521/FREEPDB1'
  docker exec -i "$C" sqlplus -s -L "$s" >/dev/null <<<"create database link old11 connect to system identified by Lab_Passw0rd1 using '//legacy:1521/XE';"
  local q="set heading off feedback off pages 0
select 'LINK ' || substr(banner, 1, 60) from v\$version@old11 where rownum = 1;"
  local r; r=$(printf '%s\nexit\n' "$q" | docker exec -i "$C" sqlplus -s -L "$s" | link_result || true)
  echo "$r" | grep -q '^LINK Oracle Database 11g' || die "the link at the default: $r"
  ok "at the default, the link works: ${r#LINK }"
  set_client 12a
  r=$(printf '%s\nexit\n' "$q" | docker exec -i "$C" sqlplus -s -L "$s" | link_result || true)
  [ "$r" = ORA-28040 ] || die "the link with ALLOWED_LOGON_VERSION_CLIENT = 12a: $r"
  ok "with SQLNET.ALLOWED_LOGON_VERSION_CLIENT = 12a on the 26ai side, the link fails with $r"
  reset
}

case "${1:-}" in
  up)       cmd_up ;;
  default)  cmd_default ;;
  strict)   cmd_strict; reset ;;
  verifier) cmd_verifier ;;
  teng)     cmd_teng ;;
  legacy)   cmd_legacy ;;
  find)     cmd_find ;;
  dblink)   cmd_dblink ;;
  all)      cmd_default; cmd_strict; cmd_verifier; cmd_teng; cmd_legacy; cmd_find; cmd_dblink
            reset
            echo ">> ALL DRILLS PASSED ($(sys_val "select version_full from v\$instance;"))" ;;
  sql)      docker exec -it "$C" sqlplus / as sysdba ;;
  down)     docker compose down ;;
  destroy)  docker compose down -v; docker volume rm "$JARS" >/dev/null 2>&1 || true ;;
  *) sed -n '2,38p' "$0"; exit 1 ;;
esac
