# Schema privileges lab — what `GRANT ... ANY ... ON SCHEMA` covers on 26ai, and what takes it away

Companion to [Oracle 26ai Schema Privileges: One Grant Covers Every Future Table. A Schema Refresh Takes It
Away.](https://uptimearchitect.com/blog/oracle-26ai-schema-privileges/)

One schema owner, HR, and four readers that get to its tables in different ways. One container, every result asserted.

| user / role | how it reads HR |
| --- | --- |
| `APP` | `SELECT ANY TABLE ON SCHEMA HR`, granted by SYS |
| `REPORTING` | `SELECT ON HR.EMPLOYEES`, a per-object grant made by HR |
| `RO` | `READ ANY TABLE ON SCHEMA HR` |
| `RL` | the role `HR_READER`, which has `SELECT ANY TABLE ON SCHEMA HR` |

## What it proves

Every drill starts from the same state: HR owns `EMPLOYEES` (2 rows) and `SALARIES`.

| drill | case | asserted |
| --- | --- | --- |
| `coverage` | what one schema grant reaches | a table HR creates later: APP reads it, REPORTING `ORA-00942`; EMPLOYEES swapped for a copy (CTAS + rename): APP reads the new one, REPORTING's grant stayed on `EMPLOYEES_OLD` (`ORA-00942` on the new); a materialized view: covered; a sequence / a function: `ORA-41900` (missing READ / EXECUTE), fixed by `SELECT ANY SEQUENCE` / `EXECUTE ANY PROCEDURE ON SCHEMA`; the grant is in `DBA_SCHEMA_PRIVS` only, not `DBA_SYS_PRIVS` or `DBA_TAB_PRIVS`; revoking one table from it: `ORA-01927`; a grant on SYS: `ORA-41905` |
| `lock` | SELECT vs READ | APP's `SELECT ... FOR UPDATE` on an HR row makes HR's own update of it wait; RO's `FOR UPDATE`: `ORA-41900` missing SELECT privilege |
| `grants` | roles, views, who can grant | through the role: SQL works, a definer's-rights procedure doesn't compile (`ORA-00942`), a view `ORA-41904`; APP's view granted to REPORTING: `ORA-01720`, works once APP's schema privilege has `WITH ADMIN OPTION`; APP granting the schema privilege: `ORA-01031`; HR, with no GRANT ANY privilege and no roles, grants `UPDATE ANY TABLE ON SCHEMA HR WITH ADMIN OPTION` and revokes the grant SYS made to APP |
| `refresh` | export, `DROP USER HR CASCADE`, import | HR's dump holds no schema grant, the grantees' dump holds APP's (`SCHEMA_GRANT`), the role's is in neither; the drop removes all 3 schema grants on HR; importing the grantees' grant first: `ORA-25705`; after `impdp` of HR, REPORTING reads, APP and RL `ORA-00942`; the grantees' grant imported after HR brings APP back; a script saved from `DBA_SCHEMA_PRIVS` before the drop brings back all 3 |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai (first run pulls the image)
./run.sh all       # every drill, about two minutes
```

```bash
./run.sh coverage  # what one schema grant reaches
./run.sh lock      # SELECT vs READ: FOR UPDATE
./run.sh grants    # roles, views, and who can grant
./run.sh refresh   # drop and re-import the schema
./run.sh sql       # SQL*Plus as APP
./run.sh down      # stop and remove the container
./run.sh destroy   # also remove the volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **Data Pump runs inside the container** as SYSTEM, into the directory `LAB_DP` (`/opt/oracle/oradata/dp`). The
  "refresh" is a schema-mode export and import into the same PDB, the way a test schema is refreshed from a copy.
- **Not covered:** privilege analysis of schema privileges (`DBA_USED_SCHEMA_PRIVS` stayed empty in a quick try), the
  schema-level privileges beyond tables, sequences and procedures, full-mode Data Pump, auditing, Database Vault, RAC.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), 2026-12-06.
