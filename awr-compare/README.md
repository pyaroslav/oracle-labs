# Oracle AWR Compare Periods lab

> 📖 **Companion post:** [How to Compare Two AWR Reports: The Slow Day Had the Same DB Time](https://uptimearchitect.com/blog/oracle-awr-compare-periods-report/)

The same regression (an index the optimizer stops using) compared with the **AWR Compare Periods report**
(`awrddrpt.sql`, or `DBMS_WORKLOAD_REPOSITORY.AWR_DIFF_REPORT_TEXT`) under different workload shapes, on the
community **Oracle Database Free** image (currently 26ai). No Oracle account, no license key, only Docker.

> **Licensing note.** On the Free image `control_management_pack_access = DIAGNOSTIC+TUNING`, so AWR and ASH work for
> learning. On Enterprise Edition they require the licensed **Diagnostics Pack**: don't run them on a database that
> isn't licensed for it.

## Quick start
```bash
./run.sh up        # start Oracle Database Free (first run pulls the image)
./run.sh all       # setup + every drill, about eight minutes; fails if any result stops reproducing
```
If port 1521 is busy: `LAB_PORT=1530 ./run.sh up`. Everything runs inside the container via `docker exec`.

## The drills
| drill | what it does | what it asserts |
| --- | --- | --- |
| `pool` | one session runs the query non-stop: 30 s with the index, 30 s without | DB time about the same and mostly DB CPU in both; at least 20x fewer executions and 20x more ms per execution; logical reads per second **down**; two plans for the SQL_ID in AWR |
| `batch` | a fixed job of 3,000 executions in two 45 s windows | the job takes 20x longer and DB time rises at least 3x |
| `literals` | the same query with literals, every text unique, 30 s good and 30 s bad | AWR stores under 5% of the statements; ASH grouped by `FORCE_MATCHING_SIGNATURE` puts most samples in one family of many SQL_IDs and shows the plan change; with `TOPNSQL => 'MAXIMUM'`, most statements have left the shared pool by snapshot time and AWR stores no more than are left |
| `length` | the same good workload, 20 s against 60 s | total DB time clearly higher, DB time per second about the same |
| `baseline` | the good period kept in a baseline, then `DROP_SNAPSHOT_RANGE` over everything | only the baseline's snapshots are left; comparing against a dropped period gives **ORA-20020**; the baseline compares against a new bad period |
| `restart` | a period with an instance restart in it (restarts the database) | **ORA-20019** |

Every drill writes its compare report to `<drill>-report.txt`. The assertions read `DBA_HIST_*` and ASH directly, not
the report's text layout.

## Other commands
```bash
./run.sh setup | pool | batch | literals | length | baseline | restart
./run.sh sql       # SQL*Plus as SYSDBA in the CDB root, where the AWR snapshots are
./run.sh down      # stop & remove the container (keeps the data volume)
./run.sh destroy   # stop & remove the container AND the data volume
```

## Connection details
| | |
| --- | --- |
| Host / port | `localhost:${LAB_PORT:-1521}` |
| Pluggable DB | `FREEPDB1` |
| App user | `labuser` / `Lab_Passw0rd1` |
| SYS / SYSTEM | `Lab_Passw0rd1` |

What the lab doesn't cover: RAC and the global compare report (`awrgdrpt.sql`), AWR data loaded from another
database, ADDM's compare analysis, I/O-bound regressions on real storage, and the HTML report.
