# Tablespace quota lab — ORA-01950 and ORA-01536, measured

Companion to [ORA-01950: CREATE TABLE Worked. The First INSERT
Didn't.](https://uptimearchitect.com/blog/oracle-ora-01950-tablespace-quota/)

`ORA-01950` means the owner of a segment has no quota on the tablespace the segment needs space in. On Oracle Database
Free 26ai (23.26.3) the message is new: `The user DEV has insufficient quota on tablespace DATA.` (21c and older:
`no privileges on tablespace 'DATA'`). This lab gives FREEPDB1 two tablespaces, `DATA` and `HIST` (`AUTOEXTEND OFF`,
sized so that free space never runs out), and finds the places where a missing or too-small quota shows up long after
the `CREATE USER`. The whole run takes about 2 minutes.

## What it proves

**Drill 1 — noquota.** `DB_DEVELOPER_ROLE`, `RESOURCE` and `CONNECT` contain no tablespace privilege. A user with
`DB_DEVELOPER_ROLE` and no quota can `CREATE TABLE` and `CREATE INDEX`: both exist with `SEGMENT_CREATED = NO`
(`deferred_segment_creation = TRUE`, the default). The **first INSERT** fails with ORA-01950. `SEGMENT CREATION
IMMEDIATE` and a CTAS with rows fail at once; a CTAS with no rows doesn't; a global temporary table needs no quota.
**SYS** inserting into the same table gets the same error, naming the owner (`The user DEV has ...`). `CONNECT,
RESOURCE` behaves the same. `ALTER USER ... QUOTA 50M ON DATA` fixes it.

**Drill 2 — takeaway.** A user with 5,000 rows, then `QUOTA 0`. The user **disappears from `DBA_TS_QUOTAS`**
(`SYS.TSQ$` still has the row: 2.1 MB used, max 0). Reads, a 1,000-row update and a 1-row insert still work. The next
extent fails with **ORA-01536** `space quota exceeded`, not ORA-01950, for SYS too, and so does `ALTER INDEX ...
REBUILD`. A new user created with `QUOTA 0` also gets ORA-01536 on its first insert: ORA-01950 only means *no quota
row at all*.

**Drill 3 — early.** `QUOTA 2M`, a table with an index, one 20,000-row insert: ORA-01536 with **1.1 MB of 2 MB used**,
because the table's next extent would have been 1 MB. The failed insert leaves **0 rows** and keeps its 1 MB of
extents, still counted against the quota; running it again allocates nothing more. `DROP TABLE` puts it in the recycle bin; a new 2 MB table then **purges the
recycle bin without a message**, and `FLASHBACK TABLE ... TO BEFORE DROP` fails with ORA-38305.

**Drill 4 — partition.** Interval partitioning by month, first partition in `DATA` (quota), new partitions `STORE IN
(HIST)` (no quota). November's 3,000 rows go in. The **first row of December** fails with ORA-01950 on `HIST`.

**Drill 5 — import.** User `SRC` (quota unlimited) with 30,000 rows; schema-mode `expdp`.
1. `impdp remap_schema=src:imp1` into a pre-created user **with no quota**: it works, because the dump's
   `TABLESPACE_QUOTA` object **gives IMP1 SRC's unlimited quota**. ("completed with 1 error(s)": the user already
   existed.)
2. The same with `include=TABLE`: tables and index created, **0 rows**, `ORA-31693 ... ORA-01950` per table, "completed
   with 2 error(s)", exit code 5. A table-mode import (`tables=src.orders`) into IMP4 with no quota: the same, an
   empty table, exit code 5, no quota given.
3. `include=TABLE` into a user with `QUOTA 1M`: the job is **SUSPENDED** (`DBA_RESUMABLE`: error 1536, timeout 7,200
   s). The import log has **no line** about it; the alert log does. Raising the quota lets it finish ("successfully
   completed").

**Drill 6 — unlimited.** `UNLIMITED TABLESPACE` can't be granted to a role (ORA-01931). Granted to a user, it lets
them put a segment in **SYSTEM**, and the user doesn't appear in `DBA_TS_QUOTAS`.

## Run it

```bash
./run.sh up        # start Oracle Database Free (gvenzl/oracle-free, public image) and wait until it's ready
./run.sh all       # setup + all six drills; exits non-zero if anything doesn't reproduce
./run.sh destroy   # remove the container and its volume
```

Single drills: `./run.sh setup | noquota | takeaway | early | partition | import | unlimited`. `./run.sh sql` opens
SQL*Plus as SYSDBA. Set `LAB_PORT` if 1521 is taken. Re-run `setup` before a single drill: it drops the lab's users
and tablespaces and recreates them.

## Not covered

RAC, other releases, `deferred_segment_creation = FALSE`, LOB and index segments in their own tablespaces, and quota
on a bigfile vs. smallfile tablespace. Byte counts depend on the extent sizes the database picks; the lab checks the
outcomes, not the exact numbers.
