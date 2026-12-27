# Object-no-longer-exists lab — ORA-08103 and ORA-10632, measured

Companion to [ORA-08103: The Report Died Halfway Through. Nothing Was
Dropped.](https://uptimearchitect.com/blog/oracle-ora-08103-object-no-longer-exists/)

`ORA-08103` stops a query that is still fetching when another session has truncated, moved or otherwise replaced the
segment it is reading. Oracle's own text says the object "has been deleted by another user", and its action is about
incomplete recovery, so people look for corruption. Nothing was deleted and nothing is corrupt. This lab, on Oracle
Database Free 26ai (23.26.3), pauses a reader after 100 rows of a full scan, runs the DDL in another session, then lets
the reader carry on. The whole run takes about a minute.

How it's built:

- Three tablespaces with `UNIFORM` extents (64 KB, 1 MB, 8 MB), so the extent layout is the same on every run.
- Each test table has 50,000 rows of `CHAR(500)`, about 28 MB. The original rows say `x`; rows loaded after the DDL say
  `z`, so a wrong mix would show.
- The reader is a PL/SQL procedure that fetches one row at a time. At row 100 it sets `V$SESSION.ACTION = 'paused'` and
  waits for a row in a control table. The driver runs the DDL once it sees the pause, then writes that row. No sleeps
  decide the timing.
- The reader reports whether its blocks came by direct path or through the buffer cache (from `V$MYSTAT`). The first
  full scan after a direct-path load reads by direct path; once the table has been scanned, the same query goes through
  the cache. The drills check which one they got before checking the result.

## What it proves

**Drill 1 — truncate.**

| Table | Reader | After `TRUNCATE` |
|---|---|---|
| 64 KB extents | direct path | ORA-08103 after 5,404 rows |
| 64 KB extents | buffer cache | ORA-08103 after 1,022 rows (also with `REUSE STORAGE`) |
| 1 MB extents | direct path | **all 50,000 old rows** of a table that was already empty |
| 1 MB extents, + reload of 50,000 new rows | direct path | ORA-08103 after 3,500 rows |
| 64 KB extents, + reload | buffer cache | ORA-08103 right after the pause |
| control: `DELETE` + `COMMIT` | buffer cache | all 50,000 rows, from undo |

No reader returned a single new (`z`) row: it gets the old rows or ORA-08103.

**Drill 2 — extents.** The same buffered reader and `TRUNCATE` in each tablespace: ORA-08103 after **1,022** rows with
64 KB extents (455 extents) and after **17,612** with 1 MB extents (29 extents), about ten extents in each time. With
8 MB extents the table has only 4 extents and the reader returns every old row: it's the number of extents
crossed that counts. The trace file names the check:
`ORA-8103 objd mismatch` between the reader's object number and the one in the segment's extent map header. The reader
fails when it goes back to the extent map.

**Drill 3 — online.** `ALTER TABLE ... MOVE ONLINE` fails a buffered reader exactly like `TRUNCATE` (1,022 rows). An
index range scan survives `ALTER INDEX ... REBUILD ONLINE`, until another table is loaded into the same tablespace and
takes the old index's space: then ORA-08103 right after the pause. `ALTER INDEX ... COALESCE` followed by the same load
is safe.

**Drill 4 — partition.** Range partitions p1 (25,000 rows) and p2 (25,000 rows), a reader of the whole table:
- `TRUNCATE PARTITION p2` or `DROP PARTITION p2` while the reader is still in p1: it reads all of p1, then fails with
  ORA-08103 at the first row of p2.
- A reader pruned to p1: unaffected.
- `EXCHANGE PARTITION p2 WITH TABLE x` (X has 10 new rows): the reader returns the **old** 25,000 rows of p2, which by
  then belong to X. Truncate and reload X, and it fails at the start of p2.

**Drill 5 — shrink.** A table with every second row deleted, row movement on:
- `SHRINK SPACE COMPACT`: the buffered reader gets its 25,000 rows.
- `SHRINK SPACE`: **ORA-10632 `invalid ROWID`**, and the reader's `WHEN OTHERS` handler doesn't catch it. A minimal
  block with `WHEN OTHERS THEN NULL` doesn't catch it either; it reaches the caller. (`oerr ora 10632`: the high water
  mark "was overwritten by a SHRINK command and the freed space was reused"; marked `*Document: NO`.)

**Drill 6 — evidence.**
- The alert log has **no** ORA-08103 lines.
- A reader that fails at the extent map leaves a trace file with the `objd mismatch` line; one that fails on reused
  space, or with ORA-10632, leaves none.
- Right after a failure, `ANALYZE TABLE ... VALIDATE STRUCTURE CASCADE` is clean and DBVERIFY finds 0 corrupt pages.
- `DATA_OBJECT_ID`: `TRUNCATE` gives a new one, `SHRINK SPACE` keeps it, `EXCHANGE PARTITION` swaps the partition's
  and the table's.
- `SELECT ... AS OF SCN` with an SCN from before the `TRUNCATE`: ORA-01466 `unable to read data - table definition has
  changed`.

## Run it

```bash
./run.sh up        # start Oracle Database Free (gvenzl/oracle-free, public image) and wait until it's ready
./run.sh all       # setup + all six drills; exits non-zero if anything doesn't reproduce
./run.sh destroy   # remove the container and its volume
```

Single drills: `./run.sh setup | truncate | extents | online | partition | shrink | evidence` (`evidence` expects an
earlier drill to have left trace files). `./run.sh sql` opens SQL*Plus as SYSDBA. Set `LAB_PORT` if 1521 is taken.
`setup` drops and recreates the lab's user and tablespaces.

The row counts are this machine's (944 MB buffer cache). The drills check the error, that it came part-way, and that
no new row was returned, not the exact row numbers. If a runner's memory makes Oracle choose a different read path,
the drill stops with "precondition" rather than a wrong result.
