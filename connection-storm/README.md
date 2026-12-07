# Connection storm lab — ORA-00020 / ORA-12516: the app server came back, its old connections never left

Companion to [ORA-12516 and ORA-00020: The App Server Came Back. Its Old Connections Never
Left.](https://uptimearchitect.com/blog/oracle-ora-00020-ora-12516-connection-storm/)

With dedicated server, every connection is a server process, and `PROCESSES` caps them for the whole instance. This
lab runs out of processes on Oracle AI Database 26ai Free and measures what the application sees, who can still log
in, what it takes to raise the limit, what a crashed app server leaves behind, what `SQLNET.EXPIRE_TIME` does about
it, and what a PDB-level `SESSIONS` cap looks like to a client.

## What it proves

Every drill starts from the same state: `PROCESSES = 200` (the image's value), the PDB's `SESSIONS` at the CDB
value, no `SQLNET.EXPIRE_TIME`, no `APP` sessions. An "app server" is a short-lived client container from the same
image with its own hostname (`appsrv1`, `appsrv2`, ...) that opens many SQL*Plus connections as `APP` through the
listener. A "crash" cuts the container off the network first and then kills it, so no FIN or RST reaches the
database.

| drill | case | asserted |
| --- | --- | --- |
| `storm` | 150 logins at once, each holding its session 15 s | some fail; the failures are `ORA-12516` / `ORA-12537`; no client sees `ORA-00020`; when a client got `ORA-12537`, the alert log or a trace file has `ORA-00020` (a burst the listener refuses entirely with `ORA-12516` never reaches the limit) |
| `dba` | the instance is full | `SYSTEM` through the listener is refused; a local SYSDBA login still gets in; further local SYSDBA logins get `ORA-00020`; `sqlplus -prelim` connects |
| `raise` | raise `PROCESSES` | `ALTER SYSTEM SET processes` fails with `ORA-02095` at 300, 200 and 150, although `V$PARAMETER` says `IMMEDIATE`; `SCOPE = SPFILE` + restart gives 300 (`SESSIONS` 472); the same storm then gets 150 of 150 in |
| `ghosts` | an app server with 80 idle connections crashes and restarts | all 80 sessions are still there a minute later; the restarted app server gets fewer than 80; `KILL SESSION ... IMMEDIATE` on only the pre-crash sessions frees their processes and leaves the live ones; a normal stop (host still up) then removes the live sessions at once |
| `dcd` | 20 connections before and 20 after `SQLNET.EXPIRE_TIME = 1`, then a crash | the 20 made after are gone within 3 minutes (printed: ~2 minutes); the 20 made before are all still there |
| `pdbcap` | `SESSIONS = 60` in the PDB, 120 logins at once | at most 60 get in and processes stay well below the limit; the rest fail with `ORA-12523` / `ORA-28547` / `ORA-12516` (no client sees `ORA-00018`); `SYSTEM` through the listener can't reach the PDB, the CDB root still works, and a SYSDBA in the root can switch into the PDB |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai (first run pulls the image)
./run.sh all       # every drill, about 6 minutes
```

```bash
./run.sh storm     # 150 logins at once
./run.sh dba       # who can log in when it's full
./run.sh raise     # PROCESSES: online vs spfile + restart
./run.sh ghosts    # a crashed app server's sessions
./run.sh dcd       # SQLNET.EXPIRE_TIME, before and after
./run.sh pdbcap    # a PDB SESSIONS cap
./run.sh sql       # SQL*Plus as SYSDBA
./run.sh down      # stop and remove the container
./run.sh destroy   # remove the container and the Oracle volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **Resources.** The storms run up to 150 SQL*Plus clients in one client container and up to ~200 Oracle processes.
- **The `raise` drill restarts the instance twice** (to 300 and back to 200).
- **The alert log** writes `ORA-00020` at most once a minute; `ORA-00018` for a PDB cap was written in some runs
  and not in others, so the lab prints it instead of asserting it.
- **Not covered:** shared server and DRCP, JDBC / ODP.NET / python-oracledb pools, RAC.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), 2026-12-03.
