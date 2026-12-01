# Reservable lab — 26ai lock-free reservations: the hot row stops queuing, your CDC stops seeing it

Companion to [Oracle 26ai Lock-Free Reservations: The Hot Row Stops Queuing. Your CDC Stops Seeing
It.](https://uptimearchitect.com/blog/oracle-26ai-lock-free-reservations/)

A column declared `RESERVABLE` (Oracle 23ai and later) can only be changed with `col = col + n` / `col - n`, and that
update doesn't lock the row: Oracle records a reservation in a journal table and applies it at commit. This lab
measures what that changes on Oracle AI Database 26ai Free: hot-row contention, when the `CHECK` constraint fires,
what a session reads, which statements fail, the redo cost, and what a Debezium (LogMiner) connector sees.

## What it proves

`APP.STOCK_PLAIN` and `APP.STOCK_RES` are identical (`ID` primary key, `NAME`, `QTY` with `check (qty >= 0)`,
`(ALL) COLUMNS` supplemental logging) except that `STOCK_RES.QTY` is `RESERVABLE`. Row 1 widget, qty 100000; row 2
gadget, qty 5.

| drill | case | asserted |
| --- | --- | --- |
| `nowait` | a second decrement of row 1 while the first transaction stays open 15 s | waits for it on `STOCK_PLAIN` (~15 s); returns at once on `STOCK_RES` (~40 ms); both decrements count |
| `hotrow` | 8 sessions x 100 transactions: `qty - 1` on row 1, 20 ms of work, commit | the slowest session ~16 s on `STOCK_PLAIN` (they queue), ~2.1 s each on `STOCK_RES`; both end at 99,200 |
| `check` | gadget qty 5 | with another session's `-3` pending, `-3` fails at once with `ORA-02290` (at the `UPDATE`) and `-2` works; another session's pending `+4` doesn't count (`-7` fails), the session's own does (`+4` then `-7` works) |
| `read` | a session reads the row after its own `-3` | still 5 before commit (the reservation is a journal row visible only to itself), 2 after |
| `rules` | assignment, mixed columns, other columns | `qty = 7`: `ORA-55746`; `qty` and `name` in one `UPDATE`: `ORA-55735`; `NAME` update and `SELECT ... FOR UPDATE` on a row with a pending reservation don't wait |
| `delete` | `DELETE` / `ALTER TABLE ADD` with a reservation pending on the row | `DELETE`: `ORA-55754` after a few seconds, before the reservation ends, with or without `DDL_LOCK_TIMEOUT`; `ALTER TABLE`: `ORA-00054` (and `DDL_LOCK_TIMEOUT` applies) |
| `overhead` | one session, 2,000 update + commit per table | more redo per transaction on `STOCK_RES` (~1,850 vs ~790 bytes) |
| `cdc` | Debezium 3.7.1 (LogMiner) on both tables | `STOCK_PLAIN`'s decrement arrives; on `STOCK_RES` a committed decrement and an `INSERT` produce no event, the task stays `RUNNING`, and the Connect log has `An unsupported operation detected for table` WARNs; capturing `SYS_RESERVJRNL_<n>` delivers each reservation as a create + delete with the delta |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai + Kafka + Kafka Connect (first run pulls ~7 GB of images)
./run.sh all       # every drill, about 8 minutes
```

```bash
./run.sh setup     # ARCHIVELOG, the connector user, the APP tables; empty Kafka + Connect
./run.sh nowait    # a second decrement waits on the normal column, not on the reservable one
./run.sh hotrow    # 8 sessions on one row: queued vs parallel
./run.sh check     # ORA-02290 at the UPDATE, counting pending reservations
./run.sh read      # the session reads the old value until it commits
./run.sh rules     # ORA-55746, ORA-55735, other columns don't wait
./run.sh delete    # ORA-55754; DDL behaves as usual
./run.sh overhead  # redo per transaction
./run.sh cdc       # Debezium skips the reservable table
./run.sh sql       # SQL*Plus as SYSDBA
./run.sh down      # stop and remove the containers
./run.sh destroy   # remove the containers and the Oracle volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **The CDC result is LogMiner's.** `V$LOGMNR_CONTENTS` shows the journal table's insert and delete as normal DML and
  the change to `STOCK_RES` as `OPERATION = 'UNSUPPORTED'` (`Object or Data type Unsupported`), with or without
  `(ALL) COLUMNS` supplemental logging. Debezium skips unsupported operations. GoldenGate and the XStream adapter
  aren't tested here.
- **Timings vary** with the machine; the drills assert ratios and bounds, not exact values. `hotrow`'s floor is
  100 x 20 ms = 2 s per session.
- **The journal table's name** contains the base table's object number, so it changes every time the lab recreates
  the table.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), Kafka 4.3.1 and Debezium
  3.7.1.Final, 2026-12-01.
