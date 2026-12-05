# JSON duality lab — what writes through a 26ai JSON-relational duality view really do

Companion to [Oracle 26ai JSON Duality Views: A Missing Field Deleted the Rows. A Missing ETAG Lost the
Update.](https://uptimearchitect.com/blog/oracle-26ai-json-duality-views/)

Two tables, `ORDERS` and `ORDER_LINES`, and a duality view `ORDERS_DV` that serves each order as one JSON document
with its lines in an array. Writes go through SQL, the way an application's data layer would send them. One
container, every result asserted.

| table / view | what it is |
| --- | --- |
| `ORDERS` | `ORDER_ID`, `CUSTOMER`, `STATUS`, and `INTERNAL_NOTE`, which the view doesn't map |
| `ORDER_LINES` | `LINE_ID`, `ORDER_ID`, `SKU`, `QTY` |
| `ORDERS_DV` | `{_id, customer, status, lines: [{lineId, sku, qty}]}`, lines `@insert @update @delete` |
| `ORDERS_NODEL_DV` | the same document, lines `@insert @update` (no delete) |

## What it proves

Every drill starts from the same state: order 1 with lines 11 (qty 10), 12 (qty 20) and 13 (qty 30).

| drill | case | asserted |
| --- | --- | --- |
| `etag` | app A keeps a copy; app B sets line 11 to 99 through the view and commits | A's copy written back **with** its ETAG: `ORA-42699`, nothing changes; the same change made in the database (`JSON_TRANSFORM` on the current document) keeps 99; A's copy written back **without** `_metadata`: accepted, no error, line 11 is 10 again |
| `omit` | app A sends back its copy (current ETAG) with lines left out | without line 13 (ETAG valid): row 13 deleted; without the `lines` field: all 3 deleted; through `ORDERS_NODEL_DV`: `ORA-40938`; an unknown field: `ORA-40944`; `INTERNAL_NOTE` survives a full replace |
| `conflict` | a batch job updates line 13 in the base table and stays open | a write through the view fails at once with `ORA-40896` (status, or the app's full document with the current ETAG) or `ORA-42698` (lines), no wait; an open change to `INTERNAL_NOTE` doesn't block a write of line 13, and fails a write of the status (same `ORDERS` row) at once with `ORA-42698`; with a view write open, a base update of another line doesn't wait, the same line waits; a base change committed during an open view write doesn't make the view's commit fail |
| `hash` | what changes the ETAG | `INTERNAL_NOTE`: no change; qty 10 → 12 → 10: the original ETAG comes back; a full replace that changes only the status writes 1 undo record, like a plain `UPDATE` |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai (first run pulls the image)
./run.sh all       # every drill, about a minute
```

```bash
./run.sh etag      # a write without the ETAG
./run.sh omit      # documents that leave lines out
./run.sh conflict  # open transactions on the document's rows
./run.sh hash      # what the ETAG is computed from
./run.sh sql       # SQL*Plus as APP
./run.sh down      # stop and remove the container
./run.sh destroy   # also remove the volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **The apps are SQL sessions.** The "copy" app A keeps is a table holding the serialized document, which is what an
  application does in memory between a GET and a PUT.
- **Not covered:** ORDS REST and the MongoDB API (not in the image), GraphQL view definitions, `NOCHECK`
  annotations, flex columns, documents with nested objects from shared tables, CDC on the base tables, RAC.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), 2026-12-05.
