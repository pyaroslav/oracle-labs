# Undo full lab — ORA-30036, measured

Companion to [ORA-30036: The Undo Tablespace Isn't Too Small. Something Is Holding
It.](https://uptimearchitect.com/blog/oracle-ora-30036-undo-tablespace/)

`ORA-30036` means a transaction needed more undo and the undo tablespace couldn't supply it: no free space, nothing
expired to reuse, and no unexpired undo it was allowed to take. This lab gives FREEPDB1 (local undo) a 30 MB undo
tablespace on Oracle Database Free 26ai (23.26.3), runs it out in the ways production does, and records what the
application, the alert log and the undo views say each time. `UNDO_RETENTION` is set to 60 s (default 900) so the
drills that wait for undo to expire take a minute. The whole run takes about 5 minutes.

## What it proves

**Drill 1 — opentxn.** A 40,000-row batch needs 21 MB of undo and runs fine alone. With a forgotten, uncommitted
30,000-row update (15.8 MB) open in another session, the same batch fails:

```text
ORA-30036: unable to extend segment by 8 in undo tablespace 'UNDO_A'
```

`V$TRANSACTION` joined to `V$SESSION` names the holder (SID, user, MB of undo, start time). When it rolls back, the batch
runs. `V$UNDOSTAT.NOSPACEERRCNT` counts the failure. **The alert log has no ORA-30036.** A trace file gets an
`ORA-30036 DIAGNOSTIC` block, "dumped to trace file at most once every 24 hours, it does not indicate any error",
with `Reason: Cannot Wrap, Fail to Steal`.

**Drill 2 — steal.** A report reads `T` for 20 s while a batch rewrites it 3 times, committing every 10,000 rows
(60 commits, about 300 MB of undo through a 30 MB tablespace). The batch finishes; the report fails with
**ORA-01555** because the batch reused the unexpired undo the report needed (`UNXPSTEALCNT` +3,264, `SSOLDERRCNT` +1).
The report has no `ORDER BY` on purpose: with one, the first fetch sorts everything into temp and needs no undo later.

**Drill 3 — guarantee.** The same pair after `ALTER TABLESPACE … RETENTION GUARANTEE`: the report finishes, the batch
fails with **ORA-30036**. Then, with **no transaction open anywhere** (28.9 MB unexpired, 0.1 MB expired), a
1,000-row update (about 0.5 MB of undo) fails with ORA-30036 too. Retried every 5 s, it worked after 36 s, once the
committed undo was older than `UNDO_RETENTION`.

**Drill 4 — resumable.** `ALTER SESSION ENABLE RESUMABLE TIMEOUT 120`, then one update of all 200,000 rows (about
105 MB of undo): `DBA_RESUMABLE` shows it `SUSPENDED` with error 30036, and the alert log records the suspension
(the only ORA-30036 line the alert log gets). `AUTOEXTEND ON MAXSIZE 200M` lets it finish; the undo datafile is
134 MB after it.

**Drill 5 — grow.** `AUTOEXTEND ON MAXSIZE UNLIMITED` (stored as 32 TB: undo tablespaces are BIGFILE on this build).
The drill 2 pair again: both finish, and the undo datafile grows from 134 MB to **542 MB**, 515 MB of it unexpired.
With room to grow, undo keeps `UNDO_RETENTION` seconds of every change instead of reusing it.

**Drill 6 — shrink.** The 542 MB doesn't come back:

| attempt | result |
| --- | --- |
| `ALTER DATABASE DATAFILE … RESIZE 30M`, no transaction open | **ORA-03297**: File contains used data beyond requested RESIZE value |
| `ALTER ROLLBACK SEGMENT … SHRINK` on all 10 undo segments, then the resize | "Rollback segment altered" each time; the resize still fails with ORA-03297 |
| new 30 MB undo tablespace, `ALTER SYSTEM SET undo_tablespace`, then `DROP TABLESPACE` the old one while one small transaction still uses it | **ORA-30013**: undo tablespace 'UNDO_A' is currently in use |
| the same drop, retried every 5 s after that transaction ended | dropped after 123 s |

## Run it

```bash
./run.sh up       # start Oracle Database Free (first run pulls the image)
./run.sh all      # setup -> opentxn -> steal -> guarantee -> resumable -> grow -> shrink (about 5 minutes)
```

```bash
./run.sh opentxn    # drill 1
./run.sh steal      # drill 2
./run.sh guarantee  # drill 3
./run.sh resumable  # drill 4
./run.sh grow       # drill 5
./run.sh shrink     # drill 6
./run.sh sql        # SQL*Plus as SYSDBA
./run.sh destroy    # remove the container and its volume
```

Run the drills in order on a fresh database (`./run.sh destroy && ./run.sh up && ./run.sh all`): drill 3 needs the
unexpired undo drill 2 leaves behind, and drills 5 and 6 work on the undo the earlier ones grew. Set `LAB_PORT` if
1521 is taken.

## Notes

- **The undo tablespace is FREEPDB1's own** (local undo is on by default). Setup creates `UNDO_A` (or `UNDO_B`) at
  30 MB, `AUTOEXTEND OFF`, and switches the PDB to it; the CDB's undo isn't touched.
- **About 540 bytes of undo per updated row** here (200-byte column, no index): 10,000 rows = 5.3 MB.
- **Exact timings vary** (how long the expired-undo retry and the drop take); the drill checks the outcome, not the
  seconds.
- **Message text** is the same as on earlier releases; unlike ORA-01653, 26ai didn't reword it.
- Demo data is generic and invented.
