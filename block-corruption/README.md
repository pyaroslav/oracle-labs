# Block corruption lab — ORA-01578, and the NOLOGGING blocks an RMAN restore can't bring back

Companion to [ORA-01578 and ORA-26040: The Restore Worked. The NOLOGGING Load Didn't Come
Back.](https://uptimearchitect.com/blog/oracle-ora-01578-nologging-corruption/)

One tablespace, `LAB`, in its own datafile, backed up with RMAN before every drill. Two kinds of damage: a block
overwritten on disk, and a NOLOGGING load that was never in the backup. One container, every result asserted.

## What it proves

Every drill starts from the same state: `APP.ORDERS` (5000 rows, primary key) in `LAB`, FORCE LOGGING off (the
default), one fresh backup of the `LAB` datafile.

| drill | case | asserted |
| --- | --- | --- |
| `checksum` | 200 random bytes in the block holding row 100 | `COUNT(*)` still returns 5000 (an index fast full scan of the primary key); a full scan and the row fail with `ORA-01578` naming the block; `V$DATABASE_BLOCK_CORRUPTION` lists it (`CHECKSUM`) and the alert log has `ORA-01578`; the next backup fails with `ORA-19566`; `VALIDATE` says `FAILED`; `RECOVER ... BLOCK` repairs it from the backup |
| `nologging` | a NOLOGGING load and index after the backup, the datafile lost and restored | `REPORT UNRECOVERABLE` lists the file beforehand; restore and recover finish with no error or warning; the logged table is complete; the loaded table and the index fail with `ORA-26040`, with no `ORA-01578`; `V$DATABASE_BLOCK_CORRUPTION` is empty, `V$NONLOGGED_BLOCK` lists the blocks; `VALIDATE` says `OK`; the next backup succeeds; `RECOVER ... BLOCK` "finishes" and changes nothing; no `ORA-26040` in the alert log; the index rebuilds, the table's rows are gone |
| `redo` | the same 20000-row direct-path insert, NOLOGGING vs LOGGING | NOLOGGING writes less than a tenth of the redo |
| `protect` | the two ways to keep the load | a backup right after the load clears `REPORT UNRECOVERABLE` and the restore brings every row back; in the PDB `ALTER PLUGGABLE DATABASE FORCE LOGGING` is `ORA-65118`, `... ENABLE FORCE LOGGING` works, and a NOLOGGING table's load then survives the restore |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai, then ARCHIVELOG mode (one restart; first run pulls the image)
./run.sh all       # every drill, about a minute
```

```bash
./run.sh checksum   # a block damaged on disk
./run.sh nologging  # a NOLOGGING load, then a restore
./run.sh redo       # how much redo NOLOGGING saves
./run.sh protect    # a backup after the load, FORCE LOGGING
./run.sh sql        # SQL*Plus as SYSDBA in FREEPDB1
./run.sh down       # stop and remove the container
./run.sh destroy    # also remove the volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **The damage is real.** `checksum` writes random bytes into the datafile with `dd` after a checkpoint and flushes
  the buffer cache; `nologging` takes the datafile offline, deletes it and restores it with RMAN. It only touches the
  lab's own tablespace, in the lab's own container.
- **Every drill deletes the lab's RMAN backups and archived logs** and takes a new backup of the `LAB` datafile, so the
  recovery area (6 GB cap) doesn't fill up across runs.
- **Block media recovery** (`RECOVER ... BLOCK`) is in Enterprise Edition and Free, not in Standard Edition 2 (Oracle
  Database Licensing Information, 26ai).
- **Not covered:** Data Guard standbys (where NOLOGGING blocks show up the same way, on the standby), `DB_BLOCK_CHECKING`,
  `DBMS_REPAIR`, lost writes (`DB_LOST_WRITE_PROTECT`), corruption inside the backup itself, ASM, RAC.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), 2026-12-08.
