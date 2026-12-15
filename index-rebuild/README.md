# Index rebuild lab — the old rebuild rules, measured

Companion to [Should You Rebuild Oracle Indexes? The Old Rules, Measured on
26ai](https://uptimearchitect.com/blog/oracle-index-rebuild/).

The classic advice says to rebuild a B-tree index when `INDEX_STATS` shows more than 20% deleted leaf rows, or when
its height is over 3, and to check with `ANALYZE INDEX … VALIDATE STRUCTURE`. This lab measures what those rules
predict on Oracle AI Database 26ai Free, and finds the shape of index that really does need maintenance.

## What it proves

All numbers from `V$MYSTAT` and `INDEX_STATS`, on a database in ARCHIVELOG mode (so redo is what production would
write). Two identical tables, R1 and R2, 1,000,000 rows each, with an index on a scattered key that grew by leaf
splits (66% used, height 3).

**Drill 1 — rules.** Delete every even id (50%) from both. `INDEX_STATS`: **50% deleted leaf rows** on both, so the
rule says rebuild. R2's index only is rebuilt:

| | R1 (left alone) | R2 (rebuilt) |
| --- | --- | --- |
| leaf blocks | 3,402 | **1,246** |
| height | 3 | 3 |
| gets per single-key lookup | 4.0 | 4.0 |
| range scan over 10% of the keys (58,224 rows) | 384 gets | **140** |
| index fast full scan | 3,481 gets | **1,257** |

The rebuild made the index smaller and every scan that reads many leaf blocks cheaper in proportion. It did not
change the height or the cost of a single-key lookup.

**Drill 2 — regrow.** 3 waves of 500,000 new rows into both:

| wave | R1 leaf splits | R2 leaf splits | R1 leaf blocks | R2 leaf blocks |
| --- | --- | --- | --- | --- |
| 1 | 57 | **1,283** | 3,459 | 2,529 |
| 2 | 1,197 | 2,453 | 4,656 | **4,982** |
| 3 | 2,073 | 288 | 6,729 | 5,270 |
| total | 3,327 | 4,024 | | |

R1 reused the space of its deleted entries (deleted leaf rows 500,000 → **0** after wave 1, no rebuild). The rebuilt
index, packed 90% full, split 22x more in wave 1, was the bigger of the two after wave 2, and the two kept trading
places. Redo over the three waves: 462 MB vs 474 MB. Key lookups: 4.0 gets on both, throughout.

**Drill 3 — queue.** Three identical queue-style tables: ids from a counter, the oldest 900,000 rows deleted except
1 in 100 stragglers, 900,000 new rows on the right. The new rows never land in the emptied part, so it stays sparse:
reading the 9,000 oldest rows by primary key costs **1,690 gets**. `INDEX_STATS` shows **47%** deleted — about the
same as drill 1, where the index healed itself.

| fix | time | redo | oldest-rows scan after | segment blocks |
| --- | --- | --- | --- | --- |
| `ALTER INDEX … COALESCE` | 0.4 s | 35 MB | 22 gets | 3,840 (unchanged) |
| `ALTER INDEX … SHRINK SPACE COMPACT` | 5.4 s | 65 MB | 22 gets | 3,840 (unchanged) |
| `ALTER INDEX … REBUILD ONLINE` | 1.3 s | 18 MB | 20 gets | 2,304 |

`REBUILD ONLINE NOLOGGING` wrote 0.2 MB of redo and left the index `LOGGING = NO` afterwards.

**Drill 4 — locks.** Another session holds an uncommitted `DELETE` of a key in the sparse part of the index:

| operation | result |
| --- | --- |
| `ANALYZE INDEX … VALIDATE STRUCTURE` | **ORA-00054** at once |
| `ANALYZE INDEX … VALIDATE STRUCTURE ONLINE` | works, `INDEX_STATS` stays **empty** |
| `ALTER INDEX … COALESCE` | 0.75 s, didn't wait, scan 24 gets after |
| `ALTER INDEX … SHRINK SPACE COMPACT` | 2.0 s, didn't wait, scan 24 gets after |
| `ALTER INDEX … REBUILD ONLINE` | **waited 13 s** for the transaction to end |
| new DML from a third session during that wait | not blocked |

The run fails if any of these stops reproducing. Exact numbers vary slightly between runs and releases (timings
most); the ratios are what the run checks.

## Run it

```bash
./run.sh up       # start Oracle Database Free (first run pulls the image)
./run.sh all      # setup -> rules -> regrow -> queue -> locks (a few minutes)
```

```bash
./run.sh setup    # ARCHIVELOG (one restart) + build R1/R2
./run.sh rules    # drill 1
./run.sh regrow   # drill 2 (after rules)
./run.sh queue    # drill 3
./run.sh locks    # drill 4
./run.sh sql      # SQL*Plus as SYSDBA
./run.sh destroy  # remove the container and its volume
```

Set `LAB_PORT` if 1521 is taken. Everything runs through `docker exec`; no Oracle client needed.

## Notes

- **Disk.** ARCHIVELOG keeps every archived log inside the container: about 1.5 GB per full run. `./run.sh destroy`
  removes it.
- **The measuring stick locks.** `VALIDATE STRUCTURE` (the only way to fill `INDEX_STATS`) needs a table lock and
  fails with ORA-00054 against any open transaction on the table. On a busy system, compare
  `DBA_INDEXES.LEAF_BLOCKS` from fresh statistics with what the keys need instead, or use
  `DBMS_SPACE.CREATE_INDEX_COST` for an estimate of a rebuilt index's size.
- **Height isn't tested here.** It stayed at 3 from 500,000 to 2,000,000 keys. The lab only shows that the rebuild
  didn't lower it.
- **NOLOGGING.** In ARCHIVELOG mode a rebuild logs about the whole index (17.7 MB for an 18 MB index). With
  `NOLOGGING` it doesn't, and blocks written that way can't be recovered from a backup taken before them: see the
  `block-corruption` lab. `FORCE LOGGING` at the database or tablespace level overrides it.
- Demo data is generic and invented.
