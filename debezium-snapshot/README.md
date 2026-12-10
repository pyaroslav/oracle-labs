# Debezium initial-snapshot lab — what the first load of an Oracle table into Kafka loses, locks and repeats

Companion to [Debezium's First Snapshot of Oracle Skips Open Transactions. The Connector Still Says
RUNNING.](https://uptimearchitect.com/blog/oracle-debezium-initial-snapshot/)

Three containers, all public images: Oracle Database Free (`gvenzl/oracle-free`, currently 26ai), a single-node Kafka
(`apache/kafka:4.3.1`, KRaft) and Kafka Connect with the Debezium Oracle connector
(`quay.io/debezium/connect:3.7.1.Final`). Every drill starts from the same two tables, `APP.ORDERS` (200,000 rows) and
`APP.SHIPMENTS` (1,000 rows), and registers its own connector with the documented minimum configuration plus only the
settings it names.

## What it proves

| drill | case | asserted |
| --- | --- | --- |
| `opentx` | a session updates row 1, inserts row 900001 and stays open; the connector takes its snapshot; the session updates row 3 and commits (default settings) | Oracle has all three changes, Kafka has **one** (row 3): row 1 keeps its old value and row 900001 doesn't exist. The task stays `RUNNING`; the only trace is the INFO line `No in-progress transactions will be captured.` |
| | `log.mining.transaction.snapshot.boundary.mode` without the `internal.` prefix | ignored, same loss |
| `boundary` | the same with `internal.log.mining.transaction.snapshot.boundary.mode=transaction_view_only` | all three changes arrive |
| `ddl` | while `ORDERS` is being read and `SHIPMENTS` waits: `DROP COLUMN`, `TRUNCATE`, `ADD` column on `ORDERS` | `ORA-00054` (the connector holds `ROW SHARE` on both tables) |
| | `CREATE INDEX` on either table | works, and the snapshot completes |
| | `ADD SUPPLEMENTAL LOG DATA` or `ADD CONSTRAINT` on the table that is still waiting | works, and the snapshot fails with `ORA-01466`; a restart sends every row again from the start |
| `undo` | 25 MB of undo, `UNDO_RETENTION` 10 s: the snapshot held for 60 s, nothing changes | completes |
| | a few seconds of heavy updates to rows not read yet | fails with `ORA-01555` |
| `purge` | the archived logs are deleted while the snapshot runs | `Snapshot completed`, then the task fails: `do not contain the offset scn ... Please perform a new snapshot`; a restart takes the whole snapshot again, or refuses with `no longer available on the server` (it depends on whether the last offset was saved) and `snapshot.mode=when_needed` takes it |
| `extended` | `snapshot.locking.mode=extended`, an idle open transaction on the table | fails with `ORA-00054` after 10 s; another session's update queues meanwhile |
| | the same on a free table | a writer waits until the table has been read |
| `incremental` | `snapshot.mode=no_data` and an incremental snapshot through the signal table | a transaction open at the start is **still lost**; a second signal after it ends delivers the row; a task restart halfway resumes instead of starting again |

## Run it

```bash
./run.sh up          # start the three containers (first run pulls ~7 GB of images)
./run.sh all         # every drill, each from setup
```

```bash
./run.sh opentx      # a transaction open at the start of the snapshot never reaches Kafka
./run.sh boundary    # the internal setting that captures it
./run.sh ddl         # what the ROW SHARE lock stops, and what gets past it and fails the snapshot
./run.sh undo        # ORA-01555: churn, not the clock
./run.sh purge       # archived logs deleted during the snapshot
./run.sh extended    # snapshot.locking.mode=extended and the writers it blocks
./run.sh incremental # no_data + incremental snapshot: resumes, but still misses the open transaction
./run.sh sql         # SQL*Plus as SYSDBA
./run.sh down        # stop (keep data)   |   ./run.sh destroy  # stop and delete the volume
```

Set `LAB_PORT` to publish Oracle on a different host port (default 1521). The drills only use `docker exec`, plus
`python3` on the host to summarise the change events (`scripts/ev.py`).

## Notes

- **The long snapshot is simulated.** 200,000 rows take seconds to read, so the drills that need something to happen
  during the snapshot freeze the Connect container (`docker pause`) once the first rows are in Kafka, do it, and
  unfreeze. The worker's group session timeout is raised so that the freeze doesn't trigger a rebalance.
- A long freeze can make the producer retry a batch, so a few rows may be in the topic twice even when the snapshot
  succeeds. The assertions count distinct rows.
- `ARCHIVELOG` mode, the log purge and the small undo tablespace only touch the lab's own database volume.
- **Not covered:** the XStream and OpenLogReplicator adapters, parallel snapshots (`snapshot.max.threads`), blocking ad
  hoc snapshots, RAC, a read-only standby as the source.
- Measured on Oracle AI Database 26ai Free 23.26.3 with Debezium 3.7.1.Final.
