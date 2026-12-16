#!/usr/bin/env bash
# Oracle tns-resolve lab — driver. Everything runs via docker, so you only need Docker.
# Companion to the post on ORA-12154 (cannot find alias) and ORA-12541 (no listener), measured with a 26ai client.
#
# Each case runs in a throwaway client container on the lab network (same image as the database: it ships SQL*Plus
# and tnsping), with its own tnsnames.ora / sqlnet.ora / TNS_ADMIN. The "firewall" is an alpine sidecar that puts
# an iptables rule in the database's network namespace.
#
#   RESOLVE  : which tnsnames.ora the client reads. The same alias is planted in several places, each copy pointing
#              at a different service name. Asserted: a tnsnames.ora in the current directory is never read;
#              TNS_ADMIN's file REPLACES the Oracle home's (an alias only in the Oracle home gets ORA-12154), but a
#              TNS_ADMIN directory with no tnsnames.ora falls back to the Oracle home's; ~/.tnsnames.ora is merged
#              on top and wins; the 26ai message names every file it searched; sqlnet.ora falls back on its own.
#   ALIAS    : the alias is in the file and still ORA-12154. Asserted: a leading space or tab; a UTF-8 BOM before
#              the first entry; NAMES.DEFAULT_DOMAIN (the message names the bare alias); a password containing @
#              (fixed by quoting it); EZCONNECT left out of NAMES.DIRECTORY_PATH. And what does NOT break it: CRLF
#              line endings, an unbalanced entry above it, a duplicate alias (the last one wins).
#   NETWORK  : what the client gets for each way the network can fail, and how long it takes. Asserted: wrong
#              port, stopped listener and a firewall that rejects with a reset all give ORA-12541 "No listener"
#              in well under a second; an ICMP host-unreachable reject gives ORA-12543; an unknown host gives
#              ORA-12545 (ORA-12262 with Easy Connect); a firewall that silently drops gives ORA-12170 after the
#              26ai client's default 20 s TCP connect timeout, or after 5 s with connect_timeout=5.
#   FAILOVER : a two-address list with a dead first address (a container that drops port 1521 silently). Asserted: every connection waits about 20 s before
#              the second address is tried; TRANSPORT_CONNECT_TIMEOUT=3 cuts it to about 3 s; an address on the
#              local subnet that nobody has fails in about 3 s (ARP) with ORA-12543; RETRY_COUNT multiplies it.
#
#   ./run.sh up        # start the database (first run pulls the image)
#   ./run.sh setup     # reset the lab: listener up, no firewall
#   ./run.sh resolve   # which tnsnames.ora wins
#   ./run.sh alias     # ORA-12154 with the alias in the file
#   ./run.sh network   # ORA-12541 / 12543 / 12545 / 12170 and their timings
#   ./run.sh failover  # a dead first address in an ADDRESS_LIST
#   ./run.sh all       # setup -> resolve -> alias -> network -> failover (about 3 minutes)
#   ./run.sh sql       # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-tns-resolve-lab
NET=ora-tns-resolve-net
IMG=gvenzl/oracle-free:latest
DEAD=ora-tns-resolve-deadhost
export LAB_PORT="${LAB_PORT:-1521}"

die() { echo "!! FAIL: $*" >&2; exit 1; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba"; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for i in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

# client <script> [args]: run scripts/lib.sh + scripts/<script>.sh in a fresh client container; keep CASE lines
client() {
  local s=$1; shift
  cat scripts/lib.sh "scripts/$s.sh" | docker run --rm -i --network "$NET" -e UNUSED_IP="${UNUSED_IP:-}" -e DEAD_IP="${DEAD_IP:-}" \
    --entrypoint bash "$IMG" -s -- "$@" 2>&1 | grep '^CASE|' || true
}

# expect <results> <case> <pattern> [min_ms] [max_ms]: print the case, fail if the result or the time is off
expect() {
  local line label ms res
  line=$(printf '%s\n' "$1" | grep "^CASE|$2|" | head -1)
  [ -n "$line" ] || die "case $2 produced no result"
  IFS='|' read -r _ label ms res <<<"$line"
  if [ "$ms" -gt 0 ]; then printf '   %-16s %6s ms  %s\n' "$label" "$ms" "$res"; else printf '   %-16s %9s  %s\n' "$label" "" "$res"; fi
  [[ "$res" =~ $3 ]] || die "$2: expected /$3/, got: $res"
  [ -z "${4:-}" ] || [ "$ms" -ge "$4" ] || die "$2: took $ms ms, expected at least $4 ms"
  [ -z "${5:-}" ] || [ "$ms" -le "$5" ] || die "$2: took $ms ms, expected at most $5 ms"
}

firewall() {  # firewall <iptables target|none>; the rules live in the database's namespace, so always flush first
  local rule=""; [ "$1" = none ] || rule=$1
  docker run --rm -i --net "container:$C" --cap-add NET_ADMIN -e RULE="$rule" alpine:3.20 sh -s < scripts/fw.sh >/dev/null \
    || die "the firewall sidecar failed"
}

listener() {  # listener <start|stop>
  docker exec "$C" lsnrctl "$1" >/dev/null 2>&1 || true
  if [ "$1" = start ]; then
    echo "alter system register;" | run_sys >/dev/null
    for i in $(seq 1 30); do
      docker exec "$C" lsnrctl status 2>/dev/null | grep -qi 'service "freepdb1"' && return 0; sleep 1
    done
    die "FREEPDB1 did not register with the listener"
  fi
}

cmd_up() { docker compose up -d; wait_healthy; }

cmd_setup() {
  wait_healthy
  firewall none
  listener start
  local r; r=$(client network up)
  expect "$r" up '^OK$'
  echo ">> Setup complete: listener up, no firewall, the client connects."
}

cmd_resolve() {
  wait_healthy
  echo ">> RESOLVE: the same alias LAB in several files, each copy pointing at a service named after its file."
  local r; r=$(client resolve)
  expect "$r" oh              'SERVICE_NAME=FROM_ORACLE_HOME'
  expect "$r" cwd             'TNS-03505'                       # a tnsnames.ora in the current directory: not read
  expect "$r" cwd_connect     '^ORA-12154: .*alias LAB in '
  expect "$r" ta_wins         'SERVICE_NAME=FROM_TNS_ADMIN'
  expect "$r" ta_hides        '^ORA-12154: .*alias LAB in /tmp/ta/tnsnames\.ora'
  expect "$r" ta_empty        'SERVICE_NAME=FROM_ORACLE_HOME'   # TNS_ADMIN dir without a tnsnames.ora: falls back
  expect "$r" dot_wins        'SERVICE_NAME=FROM_HOME_DOTFILE'
  expect "$r" dot_merge       'SERVICE_NAME=FROM_ORACLE_HOME'   # ~/.tnsnames.ora is merged, not a replacement
  expect "$r" two_files       '^ORA-12154: .*alias LAB in .*\.tnsnames\.ora, /tmp/ta/tnsnames\.ora'
  expect "$r" sqlnet_fallback 'dbhomeFree/network/admin/sqlnet\.ora'
  echo ">> RESOLVE: TNS_ADMIN replaces the Oracle home's tnsnames.ora, ~/.tnsnames.ora is merged on top, the"
  echo "   current directory is ignored, and the 26ai message names every file it searched."
}

cmd_alias() {
  wait_healthy
  echo ">> ALIAS: the alias is in the file. Each case changes one thing."
  local r; r=$(client alias)
  expect "$r" baseline     '^OK$'
  expect "$r" typo         '^ORA-12154: Cannot connect to database\. Cannot find alias LABB in '
  expect "$r" space        '^ORA-12154: .*alias LAB in '
  expect "$r" tab          '^ORA-12154: .*alias LAB in '
  expect "$r" bom_first    '^ORA-12154: .*alias LAB in '
  expect "$r" bom_second   '^OK$'
  expect "$r" crlf         '^OK$'
  expect "$r" broken_above '^OK$'
  expect "$r" duplicate    '^OK$'                              # the first copy points at NO_SUCH_SVC: the last wins
  expect "$r" domain       '^ORA-12154: .*alias LAB in '       # it looked for LAB.corp.example.com
  expect "$r" domain_fix   '^OK$'
  expect "$r" at_pw        '^ORA-12154: .*alias Passw0rd1@LAB in '
  expect "$r" at_pw_quoted '^ORA-01017'                        # parsed right; the password is simply wrong
  expect "$r" ez_on        '^OK$'
  expect "$r" ez_off       '^ORA-12154: .*alias //dbhost:1521/FREEPDB1 in '
  expect "$r" tns_off      '^ORA-12262: .*Could not resolve hostname LAB'
}

cmd_network() {
  wait_healthy
  local r
  echo ">> NETWORK: one failure at a time, from a client on the lab network."
  firewall none; listener start
  r=$(client network port);   expect "$r" port      '^ORA-12541: Cannot connect\. No listener at host .* port 1599' 0 2000
  r=$(client network nohost); expect "$r" nohost_ez '^ORA-12262: .*Could not resolve hostname nosuchhost' 0 5000
                              expect "$r" nohost    '^ORA-12545: Connect failed because target host or object does not exist' 0 5000
  listener stop
  r=$(client network stopped); expect "$r" stopped  '^ORA-12541: Cannot connect\. No listener at host .* port 1521' 0 2000
  listener start
  firewall "REJECT --reject-with tcp-reset"
  r=$(client network reset);   expect "$r" reset    '^ORA-12541: Cannot connect\. No listener at host .* port 1521' 0 2000
  firewall "REJECT --reject-with icmp-host-unreachable"
  r=$(client network unreach); expect "$r" unreach  '^ORA-12543: TNS:destination host unreachable' 0 2000
  firewall DROP
  r=$(client network drop);    expect "$r" drop     '^ORA-12170: Cannot connect\. TCP connect timeout of 20s' 18000 30000
                               expect "$r" drop_ct5 '^ORA-12170: Cannot connect\. Outbound connect timeout of 5s' 4500 9000
  firewall none
  r=$(client network up);      expect "$r" up       '^OK$'
  echo ">> NETWORK: 'No listener' only means the connection was refused: a firewall reset looks exactly the same."
  echo "   A silent drop is the slow one: 20 s by default on this 26ai client."
}

deadhost() {  # a container on the lab network that drops every packet to 1521 without answering
  docker rm -f "$DEAD" >/dev/null 2>&1 || true
  docker run -d --name "$DEAD" --network "$NET" --cap-add NET_ADMIN alpine:3.20 sh -c \
    "apk add -q --no-cache iptables >/dev/null && iptables -A INPUT -p tcp --dport 1521 -j DROP && echo DEAD_READY && exec sleep infinity" >/dev/null
  for i in $(seq 1 60); do docker logs "$DEAD" 2>/dev/null | grep -q DEAD_READY && break; sleep 1; done
  docker logs "$DEAD" 2>/dev/null | grep -q DEAD_READY || die "the dead-host container did not start"
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DEAD"
}

cmd_failover() {
  wait_healthy
  firewall none; listener start
  local ip; ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$C")
  export UNUSED_IP="${ip%.*}.250"
  export DEAD_IP; DEAD_IP=$(deadhost)
  echo ">> FAILOVER: a dead first address (deadhost $DEAD_IP drops silently; unused $UNUSED_IP), then dbhost."
  local r; r=$(client failover)
  docker rm -f "$DEAD" >/dev/null 2>&1 || true
  expect "$r" dead_alone "^ORA-12170: .*TCP connect timeout of 20s for host ${DEAD_IP//./\\.}" 18000 30000
  expect "$r" arp_alone  '^ORA-12543' 1500 8000
  expect "$r" dead_first '^OK$' 18000 30000
  expect "$r" dead_tct3  '^OK$' 2500 8000
  expect "$r" dead_ct5   '^OK$' 4500 10000
  expect "$r" arp_first  '^OK$' 1500 8000
  expect "$r" retry      '^ORA-12170: .*TCP connect timeout of 2s' 7000 14000
  echo ">> FAILOVER: a dead first address costs every new connection the full TCP timeout. Set"
  echo "   TRANSPORT_CONNECT_TIMEOUT (or connect_timeout) so failover takes seconds, not 20."
}

cmd_all() { cmd_setup; cmd_resolve; cmd_alias; cmd_network; cmd_failover; echo ">> ALL DRILLS PASSED"; }

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  resolve) cmd_resolve ;;
  alias) cmd_alias ;;
  network) cmd_network ;;
  failover) cmd_failover ;;
  all) cmd_all ;;
  sql) docker exec -it "$C" sqlplus / as sysdba ;;
  down) docker rm -f "$DEAD" >/dev/null 2>&1 || true; docker compose down ;;
  destroy) docker rm -f "$DEAD" >/dev/null 2>&1 || true; docker compose down -v ;;
  *) sed -n '2,32p' "$0"; exit 1 ;;
esac
