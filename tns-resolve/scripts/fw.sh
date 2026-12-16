# Runs in an alpine sidecar that shares the database's network namespace. RULE empty = no firewall.
apk add -q --no-cache iptables >/dev/null
iptables -F INPUT
[ -n "$RULE" ] && iptables -A INPUT -p tcp --dport 1521 ! -s 127.0.0.1 -j $RULE
iptables -S INPUT | grep -c -- '-A INPUT' || true
