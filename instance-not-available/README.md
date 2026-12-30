# Instance-not-available lab — ORA-01034 and ORA-27101, measured

Companion to [ORA-01034: ORACLE Not Available. The Database Was Up the Whole
Time.](https://uptimearchitect.com/blog/oracle-ora-01034-oracle-not-available/)

`ORA-01034` means this session couldn't attach to the instance it was looking for. A local login (no `@service`)
finds the instance's shared memory from `ORACLE_SID` and `ORACLE_HOME`, as strings; a login through the listener
doesn't use either. On Oracle Database Free 26ai (23.26.3) the message is new: `The Oracle instance is not available
for use. Start the instance.` This lab runs one instance, `FREE`, with `FREEPDB1` and an application user `APP`, and
measures what each kind of login gets with a wrong environment, through the listener, in each startup state, and
after PMON is killed. It stops and starts the instance inside the container (the container keeps running). The whole
run takes about two minutes.

## What it proves

**Drill 1 — env.** The instance is `OPEN` and `APP` connects through the listener, before and after.
- `ORACLE_SID=free` (not `FREE`): a password login gets **ORA-01034 + ORA-27101**; `/ as sysdba` says **"Connected
  to an idle instance"**; `STARTUP` from there fails with ORA-01078 / LRM-00109 (no `initfree.ora`), and the real
  instance is still `OPEN`.
- `ORACLE_SID` unset: ORA-12162.
- `ORACLE_HOME` through a symlink to the same directory, or with `//` inside the path: ORA-01034 and "idle
  instance". `STARTUP` from the symlinked home (right SID, right spfile) is refused with **ORA-00442** (Free allows
  one instance per machine); the running instance stays `OPEN` with the same shared memory key.
- `ORACLE_HOME` with a **trailing slash**: **ORA-12547** `TNS:lost contact`, not ORA-01034.
- The second `Additional information:` number differs per wrong environment; the kernel's shared memory key of the
  running instance is printed next to it, and so are the pmon process's `ORACLE_SID`/`ORACLE_HOME` and `/etc/oratab`.

**Drill 2 — listener.** A static `SID_LIST` entry (`FREE_STATIC`) with `SID_NAME = free`: remote clients get
**ORA-01034 while the database is open**; the dynamic service on the same listener works; fixing `SID_NAME` fixes it.
After `SHUTDOWN IMMEDIATE`, every dynamic service gives **ORA-12514** (SYSDBA too); only the static entry gives
ORA-01034 (SYSDBA through it: "idle instance").

**Drill 3 — states.**

| state | local system | remote FREE | APP -> FREEPDB1 | sys as sysdba -> FREE |
|---|---|---|---|---|
| NOMOUNT | ORA-01033 | ORA-12528 | ORA-12514 | ORA-12528 |
| MOUNT | ORA-01033 | ORA-01033 | ORA-12514 | connected |
| OPEN | connected | connected | connected | connected |

In NOMOUNT, `sys as sysdba` through a static entry connects.

Then `DISCARD STATE` and a restart: `FREEPDB1` comes back `MOUNTED`, its service stays registered, `APP` gets
**ORA-01109**, a local query in the PDB ORA-01219; `OPEN` + `SAVE STATE` fixes it. Last, `MEMORY_TARGET = 1500M` in
the spfile: `STARTUP` prints **ORA-00838** and ORA-01078, the alert log gets **no line** about it, logins get
ORA-01034 (local) and ORA-12514 (remote). `CREATE SPFILE FROM PFILE` (a pfile saved at setup) + `STARTUP` repairs it.

**Drill 4 — crash.** `kill -9` of the PMON process, by PID. New logins keep working (the lab requires at least 10
seconds; about a minute on a laptop), then a background process writes `terminating the instance due to ORA error
472`, local logins get ORA-01034 and `APP` ORA-12514. No shared memory is left (`/proc/sysvipc/shm`, `sysresv`), and
`STARTUP` is clean.

## Run it

```bash
./run.sh up        # start Oracle Database Free (gvenzl/oracle-free, public image) and wait until it's ready
./run.sh all       # setup + all four drills; exits non-zero if anything doesn't reproduce
./run.sh destroy   # remove the container and its volume
```

Single drills: `./run.sh setup | env | listener | states | crash` (run `setup` once first). Each drill starts by
putting the listener, spfile, instance and PDB back to normal, so they can run in any order. `./run.sh sql` opens
SQL*Plus as SYSDBA. Set `LAB_PORT` if 1521 is taken.

## Not covered

RAC and Grid Infrastructure (`srvctl` and the cluster agent start the instance), Windows services, HugePages, other
releases, and `MEMORY_TARGET` larger than `/dev/shm` (ORA-00845): Oracle Database Free refuses a valid
`MEMORY_TARGET` with ORA-56752 first. The crash timing depends on the machine; the lab checks outcomes, not exact
numbers.
