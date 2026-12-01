# Unindexed-fk lab — unindexed foreign keys on 23ai/26ai: the TM lock is gone, the DELETE still waits

Companion to [Unindexed Foreign Keys on 23ai and 26ai: The TM Lock Is Gone. The DELETE Still
Waits.](https://uptimearchitect.com/blog/oracle-unindexed-foreign-key-23ai/)

The textbook (and Oracle's Concepts guide, still in 23ai and 26ai) says that a `DELETE` on a parent table whose
child's foreign-key column has no index takes a full table lock on the child: it waits on `enq: TM - contention`,
every DML on the child queues behind it, and deadlocks show `TM` resources. This lab measures it on Oracle
Database Free 26ai and, for comparison, on 21c XE. On 21c it's exactly the textbook. On 26ai the child no longer
freezes, but the parent `DELETE` still waits for every open transaction on the child, under
`enq: TX - row lock contention`, still deadlocks (with `TX` in the graph) and still scans the whole child table
for each row it deletes.

## What it proves

`APP.CUSTOMERS` has 1,000 rows (1-500 have orders, 501-1000 have none); `APP.ORDERS` has 200,000 rows and a foreign
key `ORDERS.CUSTOMER_ID -> CUSTOMERS` with no index. The blocker updates order 7 (customer 7) and stays open for
15 s. The parent statement deletes customer 998, who has no orders.

| drill | case | asserted |
| --- | --- | --- |
| `block` | parent `DELETE` vs one unrelated, uncommitted change on the child | it waits until the blocker ends (~14 s), on `enq: TX - row lock contention` with `blocking_session` = the blocker, never `enq: TM - contention`; a new order inserted meanwhile runs at once (~35 ms); a child transaction started after the `DELETE` doesn't extend the wait; an `UPDATE` of the parent key waits too; an `UPDATE` of a non-key parent column doesn't wait |
| `timeout` | `DDL_LOCK_TIMEOUT = 3` in the deleting session | no effect: the `DELETE` still waits for the blocker, no `ORA-00054` |
| `deadlock` | two sessions each insert an order, then each delete a different customer | `ORA-00060`; the deadlock graph shows `TX` resources (held `X`, wanted `S`), not `TM` |
| `cost` | delete 100 customers that have no orders | ~57,000 session logical reads without the index (one full scan of the 622-block `ORDERS` per row), about 510 with it |
| `index` | `CREATE INDEX` on `ORDERS(CUSTOMER_ID)` | the `block` case no longer waits (~35 ms); an uncommitted order for the **same** customer still makes the `DELETE` wait (that's the real constraint check) |
| `order` | composite indexes | `(AMOUNT, CUSTOMER_ID)` doesn't help (still waits); `(CUSTOMER_ID, AMOUNT)` does |
| `find` | the query from the post | lists `ORDERS.ORDERS_CUSTOMER_FK (CUSTOMER_ID)` with no index and with `(AMOUNT, CUSTOMER_ID)`; nothing with `(CUSTOMER_ID, AMOUNT)` |
| `legacy` | `block` + `deadlock` on Oracle Database 21c XE, in a throwaway container | `enq: TM - contention`; a new order queues behind the waiting `DELETE` (~8 s); `TM` resources (`SX` held, `SSX` wanted) in the deadlock graph |

## Run it

```bash
./run.sh up        # start Oracle Database Free 26ai (first run pulls the image)
./run.sh all       # every 26ai drill, each from setup, about 3 minutes
./run.sh legacy    # the 21c comparison: pulls gvenzl/oracle-xe:21-slim (~2 GB), runs, removes the container
```

```bash
./run.sh setup     # reset: tables recreated, APP sessions killed, no index on ORDERS.CUSTOMER_ID
./run.sh block     # the parent DELETE waits, nothing queues behind it
./run.sh timeout   # DDL_LOCK_TIMEOUT doesn't bound the wait
./run.sh deadlock  # ORA-00060 with TX in the graph
./run.sh cost      # logical reads per deleted parent row, with and without the index
./run.sh index     # the index removes the wait, except for the same parent key
./run.sh order     # the FK columns have to lead the index
./run.sh find      # the find-unindexed-FKs query
./run.sh sql       # SQL*Plus as SYSDBA
./run.sh down      # stop and remove the container
./run.sh destroy   # remove the container and its volume
```

## Notes

- **When did it change?** The same probe on 23ai Free 23.5 behaved like 26ai; 21c XE 21.3 behaved like the
  textbook. I haven't found the change in Oracle's documentation; the 23ai and 26ai Concepts guides still
  describe the full table lock on the child.
- **Why the DELETE still waits** is my reading, not documented: to prove no child row points at the parent key,
  Oracle scans the child, and it waits for transactions with uncommitted changes there. The lab asserts the
  effect, not the mechanism.
- **CI** runs the 26ai drills (`./run.sh all`). `legacy` is run by hand, because it pulls a second image.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`) and Oracle Database 21c XE 21.3
  (`gvenzl/oracle-xe:21-slim`), 2026-11-30.
