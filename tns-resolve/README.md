# TNS resolve lab — ORA-12154 and ORA-12541, measured

Companion to [ORA-12154: The Alias Is in tnsnames.ora. The Client Is Reading a Different
File.](https://uptimearchitect.com/blog/oracle-ora-12154-tns-could-not-resolve/)

`ORA-12154` and `ORA-12541` fail before the database is involved: the client couldn't turn the name into an
address, or nothing at that address accepted the connection. This lab measures, with the 26ai client (23.26.3) that
ships in the Oracle Database Free image, which file the client actually reads, why an alias that is in the file can
still be "not found", and which error and how long each way the network can fail produces.

## What it proves

Every case runs in a fresh client container on the lab network, with its own files and environment.

**Drill 1 — resolve.** The same alias `LAB` is planted in several places, each copy pointing at a service named
after its file, and `tnsping` reports which one the client resolved:

| files present | resolved from |
| --- | --- |
| `$ORACLE_HOME/network/admin/tnsnames.ora` only | the Oracle home |
| `tnsnames.ora` in the current directory only | **nothing** (TNS-03505): the current directory isn't read |
| Oracle home + `$TNS_ADMIN/tnsnames.ora` | `TNS_ADMIN` |
| alias only in the Oracle home, `TNS_ADMIN`'s file has other aliases | **ORA-12154** naming `/tmp/ta/tnsnames.ora` |
| `TNS_ADMIN` set to a directory with no `tnsnames.ora` | the Oracle home (it falls back) |
| Oracle home + `TNS_ADMIN` + `~/.tnsnames.ora` | **`~/.tnsnames.ora`** |
| alias only in the Oracle home, `~/.tnsnames.ora` has other aliases | the Oracle home (merged, not replaced) |

The 26ai message names every file it searched: `Cannot find alias LAB in /opt/oracle/.tnsnames.ora,
/tmp/ta/tnsnames.ora.` A `TNS_ADMIN` directory with no `sqlnet.ora` uses the Oracle home's `sqlnet.ora`.

**Drill 2 — alias.** The alias is in the file, one thing changed per case:

| change | result |
| --- | --- |
| a space or a tab before `LAB =` | **ORA-12154** |
| a UTF-8 BOM before the first entry | **ORA-12154** for that entry; the second entry works |
| `NAMES.DEFAULT_DOMAIN = corp.example.com` in `sqlnet.ora` | **ORA-12154** "Cannot find alias LAB" (it looked for `LAB.corp.example.com`) |
| password `Lab@Passw0rd1` unquoted | **ORA-12154** "Cannot find alias Passw0rd1@LAB"; quoted: parsed correctly |
| `NAMES.DIRECTORY_PATH = (TNSNAMES)`, Easy Connect string | **ORA-12154** "Cannot find alias //dbhost:1521/FREEPDB1" |
| `NAMES.DIRECTORY_PATH = (EZCONNECT)`, alias | **ORA-12262** "Could not resolve hostname LAB" |
| CRLF line endings | works |
| an entry above it with a missing `)` | works |
| the alias twice, first copy pointing at a wrong service | works: the last one wins |

**Drill 3 — network.** One failure at a time:

| what's wrong | error | time |
| --- | --- | --- |
| wrong port | ORA-12541 No listener at host … port 1599 | 0.2 s |
| listener stopped | ORA-12541 | 0.2 s |
| listener up, firewall rejects with a TCP reset | **ORA-12541** (same text) | 0.2 s |
| firewall rejects with ICMP host-unreachable | ORA-12543 destination host unreachable | 0.2 s |
| host name doesn't resolve | ORA-12545 (descriptor) / ORA-12262 (Easy Connect) | < 2 s |
| firewall silently drops | **ORA-12170 TCP connect timeout of 20s** | 20 s |
| same, with `connect_timeout=5` | ORA-12170 Outbound connect timeout of 5s | 5 s |

**Drill 4 — failover.** An `ADDRESS_LIST` with a dead first address, then the good one:

| first address | setting | result |
| --- | --- | --- |
| a host that drops 1521 silently | none | connects after **20 s** |
| same | `TRANSPORT_CONNECT_TIMEOUT=3` | connects after 3 s |
| same | `CONNECT_TIMEOUT=5` | connects after 5 s |
| unused IP on the local subnet (ARP fails) | none | connects after 3 s; alone it's ORA-12543 |
| the silent host, alone | `RETRY_COUNT=2 RETRY_DELAY=1 TRANSPORT_CONNECT_TIMEOUT=2` | ORA-12170 after 8 s |

The run fails if any of these stops reproducing. Times are asserted with wide bounds; they vary a little between
runs.

## Run it

```bash
./run.sh up       # start Oracle Database Free (first run pulls the image)
./run.sh all      # setup -> resolve -> alias -> network -> failover (about 3 minutes)
```

```bash
./run.sh resolve  # drill 1
./run.sh alias    # drill 2
./run.sh network  # drill 3 (stops/starts the listener, adds firewall rules)
./run.sh failover # drill 4
./run.sh sql      # SQL*Plus as SYSDBA
./run.sh destroy  # remove the container and its volume
```

Set `LAB_PORT` if 1521 is taken. The clients run as containers on the lab network; no Oracle client needed.

## Notes

- **Client version matters.** These are the 26ai client's messages and defaults. Older clients print
  `ORA-12154: TNS:could not resolve the connect identifier specified` and `ORA-12541: TNS:no listener`, without
  the file or the host, and their default TCP connect timeout differs. JDBC thin doesn't read `sqlnet.ora` and finds
  `tnsnames.ora` through `oracle.net.tns_admin` or `TNS_ADMIN` in the URL; it isn't tested here.
- **The firewall** is an alpine sidecar in the database's network namespace (`iptables` on port 1521, loopback
  excluded so the database's own health check keeps working). `./run.sh setup` removes the rules.
- **The dead addresses.** The silent one is a small container on the lab network (`ora-tns-resolve-deadhost`)
  whose firewall drops every packet to port 1521; the drill starts and removes it. The ARP one is an unused
  address on the lab subnet.
- Demo data is generic and invented.
