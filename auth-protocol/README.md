# Auth-protocol lab — ORA-28040 and ORA-01017 after moving to 23ai/26ai

Companion to [ORA-28040 After the Move to 26ai: Rolling Back the Setting Made It
Worse](https://uptimearchitect.com/blog/oracle-ora-28040-authentication-protocol/)

Which clients can log in to Oracle AI Database 26ai, and what happens when `SQLNET.ALLOWED_LOGON_VERSION_SERVER` is
tightened, rolled back, or meets accounts that came from an 11g database. Four clients log in to the 26ai PDB through
the listener, and every result is asserted:

| client | where it runs |
| --- | --- |
| SQL*Plus 11.2.0.2 | the 11g XE container (`legacy`) |
| JDBC 11.2.0.4 (`ojdbc6`) | Java 8 (`eclipse-temurin:8-jre`) |
| SQL*Plus 26ai | the 26ai container, through its listener |
| JDBC 19.24 (`ojdbc8`) | Java 8 |

The two JDBC drivers are downloaded from Maven Central on `./run.sh up` and checked against their SHA-256; they're
not in this repository.

## What it proves

Every drill starts from the same state: no `SQLNET.ALLOWED_LOGON_VERSION_*` line in the 26ai `sqlnet.ora` (so the
default, 12), no lab accounts besides `APP`, no database link.

| drill | case | asserted |
| --- | --- | --- |
| `default` | the default setting | all four clients log in; `APP` has the `11G 12C` password versions |
| `strict` | `ALLOWED_LOGON_VERSION_SERVER = 12a`, no restart | both 11.2 clients get `ORA-28040`, both newer ones log in; no `ORA-28040` in the unified audit trail (with `ORA_LOGON_FAILURES` on; a wrong password is there), the alert log or the listener log; 8 `ORA-28040`s don't count toward a 5-attempt lockout; control: back at the default with no password change, all four log in again |
| `verifier` | a password reset while 12a is set, then back to the default | the reset leaves only `12C`; the 11.2 clients then get `ORA-01017` with the right password; with `FAILED_LOGIN_ATTEMPTS 5` the old client locks the account and the newer client gets `ORA-28000` too; a reset under the default gives `11G 12C` and all four log in |
| `teng` | `ALLOWED_LOGON_VERSION_SERVER = 8` | a new password still gets only `11G 12C`; a 10G-only hash in `IDENTIFIED BY VALUES` fails with `ORA-02153` |
| `legacy` | two 11g accounts (`10G` only; `10G 11G`) through Data Pump into 26ai | `ORA-39384`; the 10G-only account arrives with no password version, `EXPIRED & LOCKED`, and every client gets `ORA-28000`; the other arrives `OPEN` and all four log in; under 12a the newer clients get `ORA-01017` for it; a password reset fixes the first |
| `find` | one held session per client | `V$SESSION_CONNECT_INFO.CLIENT_VERSION` shows `11.2.0.2.0` and `11.2.0.4.0` for the old clients |
| `dblink` | a database link from 26ai to the 11g database | it works at the default; with `SQLNET.ALLOWED_LOGON_VERSION_CLIENT = 12a` on the 26ai side it fails with `ORA-28040` |

## Run it

```bash
./run.sh up        # 26ai Free + 11g XE (first run pulls the images and the two JDBC drivers)
./run.sh all       # every drill, about 2 minutes
```

```bash
./run.sh default   # the default setting
./run.sh strict    # 12a
./run.sh verifier  # a password reset under 12a, then a rollback
./run.sh teng      # no 10G password version
./run.sh legacy    # 11g accounts through Data Pump
./run.sh find      # which client versions are connected
./run.sh dblink    # a database link to 11g
./run.sh sql       # SQL*Plus as SYSDBA (26ai)
./run.sh down      # stop and remove the containers
./run.sh destroy   # also remove the Oracle volume and the JDBC driver volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **No restarts.** `sqlnet.ora` changes apply to new connections.
- **The image's DEFAULT profile has no failed-login limit**, so the lockout cases use a profile with
  `FAILED_LOGIN_ATTEMPTS 5`.
- **The 10G-only account** is made on 11g the way old accounts got that way: its own 10G hash is re-applied with
  `IDENTIFIED BY VALUES`, and the lab checks that it logs in on 11g before the export.
- **Not covered:** clients older than 11.2 (none is available from an official public source), ODP.NET,
  python-oracledb, OCI clients other than SQL*Plus, Kerberos/RADIUS/TLS authentication, RAC.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`) and Oracle Database 11g XE
  11.2.0.2 (`gvenzl/oracle-xe:11`), 2026-12-04.
