# SQL Firewall lab — 26ai SQL Firewall: the allow list learns your app, then a new server can't log in

Companion to [Oracle 26ai SQL Firewall: The Allow List Learns Your App. Then a New Server Can't Log
In.](https://uptimearchitect.com/blog/oracle-26ai-sql-firewall/)

SQL Firewall (`DBMS_SQL_FIREWALL`) captures the SQL and the session context (client IP, OS user, OS program) of one
database user, turns the capture into an allow list, and then logs or blocks anything outside it. This lab runs it on
Oracle AI Database 26ai Free and measures what the defaults do, what counts as "the same SQL", what a new app server
runs into, how to recover from a blocked statement, and what the violation log costs.

## What it proves

Every drill starts from the same state: user `APP` (table `ORDERS`, 1,000 rows; procedure `MARK_PAID`), a capture of
a "daytime" workload run on the database host (lookups by id with a literal, a status update, `MARK_PAID`), then
`GENERATE_ALLOW_LIST` and `ENABLE_ALLOW_LIST('APP')` with the defaults. A month-end report (a `GROUP BY` over
`ORDERS`) isn't part of the capture. "Another app server" is a short-lived client container with its own hostname.

| drill | case | asserted |
| --- | --- | --- |
| `capture` | `ENABLE_ALLOW_LIST` with the defaults | `ENFORCE_ALL`, `BLOCK = N`: the month-end report runs and is only logged (`SQL violation`, `Allowed`); the allowed OS program includes the client's host name (`sqlplus@dbhost (TNS V1-V3)`); SYS can't be captured (`ORA-47621`) |
| `block` | `BLOCK = TRUE` | the captured lookup runs with other literals, case and spacing; the month-end report, the lookup with its columns swapped, and the lookup with a bind variable instead of a literal fail with `ORA-47605` |
| `release` | a deploy adds a column to the `UPDATE` inside `MARK_PAID` | `exec mark_paid(...)` fails with `ORA-47605`, raised inside `APP.MARK_PAID` |
| `newhost` | the same app from `appsrv2`, then `appsrv3` | `appsrv2` can't log in (`ORA-47605`, `Context violation`); allowing its IP isn't enough; allowing `sqlplus@appsrv2 (TNS V1-V3)` lets it in; `appsrv3` is refused again, also with `sqlplus@%` and any IP allowed; with `ENFORCE_SQL` it logs in and only its SQL is checked; back on `ENFORCE_ALL`, a bare `%` program lets `appsrv4` in |
| `recover` | the report blocked in an open session | `APPEND_ALLOW_LIST(..., VIOLATION_LOG)` fixes it in that session without a reconnect, and also allows a swapped-column probe from the same log; `APPEND_ALLOW_LIST_SINGLE_SQL` with the report's signature allows only the report |
| `logonly` | `BLOCK = FALSE`, 100,000 executions of one unlisted statement | 100,000 violation rows (`SYS.VIOLATION_LOG$` in SYSAUX grows by ~13 MB on a fresh volume, printed); `PURGE_LOG` empties it |
| `jobs` | a scheduler job created by `APP` runs an unlisted `UPDATE` | `EXCLUDE_JOBS = Y` by default: the job runs it as `APP`, nothing logged; with `INCLUDE(SCHEDULER_JOB)` it fails with `ORA-47605`, a context violation (the job slave isn't on the allow list) |
| `overhead` | 200,000 executions of an allowed statement in PL/SQL | enforced vs allow list disabled: within 50% (printed: ~0.70 s vs ~0.69 s) |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai (first run pulls the image)
./run.sh all       # every drill, about 5 minutes
```

```bash
./run.sh capture   # defaults: logged, not blocked
./run.sh block     # what counts as the same SQL
./run.sh release   # a changed procedure body
./run.sh newhost   # another app server
./run.sh recover   # append from the violation log vs one statement
./run.sh logonly   # the violation log's size
./run.sh jobs      # scheduler jobs
./run.sh overhead  # enforced vs disabled
./run.sh sql       # SQL*Plus as SYSDBA
./run.sh down      # stop and remove the container
./run.sh destroy   # remove the container and the Oracle volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **Licensing.** SQL Firewall is part of Oracle Database Free. On Enterprise Edition it comes with the Database
  Vault option (or Oracle Audit Vault and Database Firewall); check the Licensing Information User Manual for your
  edition before you use it outside a lab.
- **The program name is the client's.** SQL*Plus reports `sqlplus@<host> (TNS V1-V3)`. Other drivers report other
  strings; check `V$SESSION.PROGRAM` for your application before you enforce context.
- **Job slaves.** With `INCLUDE(SCHEDULER_JOB)`, a job needs its own session context on the allow list: include jobs
  before the capture and let them run during it.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), 2026-12-02.
