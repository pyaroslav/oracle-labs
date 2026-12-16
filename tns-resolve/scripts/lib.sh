# Sourced by every client script. Runs inside a throwaway client container (same image as the database: it ships
# SQL*Plus and tnsping). Prints one line per case: CASE|<label>|<ms>|<OK or the first error line>
OHA=$ORACLE_HOME/network/admin
GOOD='(DESCRIPTION=(ADDRESS=(PROTOCOL=TCP)(HOST=dbhost)(PORT=1521))(CONNECT_DATA=(SERVICE_NAME=FREEPDB1)))'
cp "$OHA/tnsnames.ora" /tmp/tnsnames.orig; cp "$OHA/sqlnet.ora" /tmp/sqlnet.orig
reset_files() {
  cp /tmp/tnsnames.orig "$OHA/tnsnames.ora"; cp /tmp/sqlnet.orig "$OHA/sqlnet.ora"
  rm -rf /tmp/ta /tmp/cwd "$HOME/.tnsnames.ora"; mkdir -p /tmp/ta /tmp/cwd; unset TNS_ADMIN; cd /tmp/cwd || exit 1
}
entry() { echo "$1 = (DESCRIPTION=(ADDRESS=(PROTOCOL=TCP)(HOST=dbhost)(PORT=1521))(CONNECT_DATA=(SERVICE_NAME=$2)))"; }
# try <label> <connect identifier> [user/password]: connect as SYSTEM, run one query, report the result and the time
try() {
  local s e out r
  s=$(date +%s%N)
  out=$(printf "set heading off feedback off\nselect 'CONNECTED' from dual;\nexit\n" | sqlplus -s -L "${3:-system/Lab_Passw0rd1}@$2" 2>&1)
  e=$(date +%s%N)
  if printf '%s\n' "$out" | grep -q '^CONNECTED'; then r=OK; else
    r=$(printf '%s\n' "$out" | tr '\n' ' ' | grep -o 'ORA-[0-9]*:.*' | sed 's/ *Help:.*//; s/ *(CONNECTION_ID=[^)]*)//; s/  */ /g; s/ *$//' | head -1)
    [ -n "$r" ] || r="NO-ORA: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-120)"
  fi
  echo "CASE|$1|$(( (e - s) / 1000000 ))|$r"
}
# resolved <label> <alias>: which SERVICE_NAME tnsping resolved the alias to (each planted copy names its file)
resolved() {
  local out; out=$(tnsping "$2" 2>&1)
  echo "CASE|$1|0|$(printf '%s\n' "$out" | grep -o 'SERVICE_NAME=[A-Z_0-9]*\|TNS-[0-9]*' | head -1)"
}
