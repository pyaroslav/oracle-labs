# Tablespace full lab — ORA-01653 with AUTOEXTEND ON, measured

Companion to [ORA-01653: AUTOEXTEND Is On. The Tablespace Is Still
Full.](https://uptimearchitect.com/blog/oracle-ora-01653-unable-to-extend-table/)

`ORA-01653` means a segment needed one more extent and the tablespace couldn't supply it. This lab runs
Oracle Database Free 26ai (23.26.3) out of space in each of the ways that `AUTOEXTEND ON` doesn't prevent, and records
what the application, the alert log and the usual monitoring views say each time. Every datafile is a few MB, so the
whole run takes under a minute.

## What it proves

**Drill 1 — messages.** `AE_DATA` and `IX_DATA` are 5 MB, `AUTOEXTEND ON NEXT 1M MAXSIZE 12M`; `LOB_DATA` is 12 MB.

| what ran out | error |
| --- | --- |
| a table | **ORA-01653: unable to increase tablespace AE_DATA by 1MB during insert or update on table APP.T_AE** (wording on the 26ai build tested) |
| an index | ORA-01654: unable to extend index APP.T_IX_PAD by 128 in tablespace IX_DATA |
| a SecureFiles LOB | ORA-01691: unable to extend lob segment APP.SYS_LOB… by 1024 in tablespace LOB_DATA (2 MB still free) |
| the user's quota | ORA-01536: space quota exceeded for tablespace 'Q_DATA' |
| a new table's first row, in the full tablespace | `CREATE TABLE` succeeds; the `INSERT` gets **ORA-01658** unable to create INITIAL extent, and the alert log adds an **ORA-01652: unable to grow temp segment in tablespace AE_DATA** line for it |

**Drill 2 — unlimited.** `MAXSIZE UNLIMITED` is stored as 32,768 MB (32 GB) for a SMALLFILE datafile with 8 KB blocks,
and 32 TB for BIGFILE. A SMALLFILE tablespace with `MAXSIZE UNLIMITED` whose datafile sits on a 48 MB filesystem fails
with the **same ORA-01653**. Only the alert log says why: `ORA-27072: File I/O error`, `No space left on device`.

**Drill 3 — frag.** A 16 MB `AUTOALLOCATE` tablespace filled with one-extent tables, every other one dropped:
7.5 MB free in 120 chunks of 64 KB. A table growing into it gets its first 16 extents of 64 KB, then needs 1 MB, and
fails with **ORA-01653 … by 1MB** with 6.5 MB still free. `ALTER TABLESPACE … COALESCE` changes nothing. The same
pattern in a `UNIFORM SIZE 64K` tablespace: the table uses every hole (7.5 MB, 0 chunks left).

**Drill 4 — recyclebin.** A 7 MB table dropped without `PURGE` sits in the recycle bin. A new table in the same
tablespace grows to 11 MB before ORA-01653: Oracle purged the dropped table to make room, without a message, and
`FLASHBACK TABLE … TO BEFORE DROP` then fails with ORA-38305.

**Drill 5 — metrics.** What the usual checks said about the tablespaces that had just failed:

| tablespace | `DBA_TABLESPACE_USAGE_METRICS` | `DBA_FREE_SPACE` | `DBA_DATA_FILES` size / MAXBYTES |
| --- | --- | --- | --- |
| AE_DATA (at MAXSIZE) | 100% | none | 12 / 12 MB |
| LOB_DATA | 78% | 2.6 MB, largest 2 MB | 12 MB / not autoextensible |
| DISK_DATA (filesystem full) | 92% of 48 MB | none | 44 / **32,768 MB** |
| FRAG_DATA (64 KB holes) | **59%** | 6.5 MB, largest 64 KB | 16 MB / not autoextensible |

**Drill 6 — resumable.** `ALTER SESSION ENABLE RESUMABLE TIMEOUT 5`: the insert waits, then fails after about 6 s with
ORA-30032 + ORA-01653. With `TIMEOUT 120`: `DBA_RESUMABLE` shows it `SUSPENDED` with error 1653, the session waits on
`statement suspended, wait error to be cleared`, the alert log records the suspension, and raising MAXSIZE lets the
same statement finish (2,000 rows, committed).

## Run it

```bash
./run.sh up       # start Oracle Database Free (first run pulls the image)
./run.sh all      # setup -> messages -> unlimited -> frag -> recyclebin -> metrics -> resumable (under a minute)
```

```bash
./run.sh messages    # drill 1
./run.sh unlimited   # drill 2
./run.sh frag        # drill 3
./run.sh recyclebin  # drill 4
./run.sh metrics     # drill 5
./run.sh resumable   # drill 6
./run.sh sql         # SQL*Plus as SYSDBA
./run.sh destroy     # remove the container and its volume
```

Run the drills in order on a fresh database (`./run.sh destroy && ./run.sh up && ./run.sh all`): later drills use
the full tablespaces the earlier ones leave behind. Set `LAB_PORT` if 1521 is taken.

## Notes

- **The small filesystem** is a 48 MB `tmpfs` mounted at `/u02/smallfs` (see `docker-compose.yml`).
- **SMALLFILE on purpose.** This image's `DEFAULT_TBS_TYPE` is `BIGFILE`, so every drill tablespace except `BIG_BF`
  says `SMALLFILE` explicitly.
- **Message text is 26ai's.** On 19c, ORA-01653 reads `unable to extend table APP.T_AE by 128 in tablespace AE_DATA`.
  On 26ai the index and LOB errors keep that older form; only the table error changed.
- Demo data is generic and invented.
