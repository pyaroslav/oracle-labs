# Roles in PL/SQL lab — why a grant that works in SQL*Plus fails inside a procedure

Companion to [ORA-01031 and ORA-00942 Inside a Procedure: The Grant Works in SQL*Plus. Roles Don't
Count.](https://uptimearchitect.com/blog/oracle-ora-01031-roles-in-plsql/)

One owner, HR, and one application user, APP, that gets its privileges through roles. One container, every result
asserted.

| user | privileges |
| --- | --- |
| `HR` | owns `EMP` (2 rows) |
| `APP` | `SELECT ON HR.EMP` only through the role `EMP_READER`; `CREATE TABLE` only through `DB_DEVELOPER_ROLE`; `CREATE SESSION`, `CREATE PROCEDURE`, `CREATE VIEW` granted directly |
| `APP2` | `CREATE SESSION` only |

## What it proves

Every drill starts from the same state.

| drill | case | asserted |
| --- | --- | --- |
| `roles` | the same privileges in SQL and in a definer's-rights procedure | in SQL, APP reads `HR.EMP` and creates a table; `SESSION_ROLES` has rows in SQL, none inside the procedure; static SQL on `HR.EMP` compiles with errors (`ORA-00942`); the same query as dynamic SQL compiles and fails when run (`ORA-00942`); `CREATE TABLE` through `EXECUTE IMMEDIATE`: `ORA-01031`; `SET ROLE` in a procedure: `ORA-06565`; a view on `HR.EMP`: `ORA-41904` |
| `invoker` | `AUTHID CURRENT_USER` | called by APP, it reads `HR.EMP`; called from a definer's-rights procedure, `ORA-00942`; a scheduler job running it succeeds, a job running the definer's-rights wrapper fails with `ORA-00942` |
| `cbac` | the role granted to the procedure (`GRANT EMP_READER TO PROCEDURE ...`) | dynamic SQL works; static SQL still doesn't compile (`ORA-00942`); `DB_DEVELOPER_ROLE` granted to the DDL procedure makes its `CREATE TABLE` work |
| `direct` | grants made to APP itself | `SELECT ON HR.EMP` granted to APP: the static procedure compiles and returns 2, the view is created; granting the view to APP2: `ORA-01720` until HR's grant has `WITH GRANT OPTION`; `SELECT ANY TABLE ON SCHEMA HR` through a role: still `ORA-00942`; granted directly: compiles |

## Run it

```bash
./run.sh up        # Oracle Database Free 26ai (first run pulls the image)
./run.sh all       # every drill, under a minute
```

```bash
./run.sh roles     # SQL vs a definer's-rights procedure
./run.sh invoker   # AUTHID CURRENT_USER, called directly, from a procedure, from a job
./run.sh cbac      # roles granted to the procedure
./run.sh direct    # direct grants, views, schema privileges
./run.sh sql       # SQL*Plus as APP
./run.sh down      # stop and remove the container
./run.sh destroy   # also remove the volume
```

`LAB_PORT=1522 ./run.sh up` if 1521 is taken.

## Notes

- **Scheduler jobs** run in their own session as the job owner (`use_current_session => false`); the lab reads the
  result from `USER_SCHEDULER_JOB_RUN_DETAILS`.
- **Not covered:** `ACCESSIBLE BY`, `INHERIT PRIVILEGES` for invoker's-rights code run by more privileged users, roles
  granted to packages and triggers, secure application roles, Real Application Security, RAC.
- Measured on Oracle AI Database 26ai Free 23.26.3 (`gvenzl/oracle-free:latest`), 2026-12-23.
