-- Run as SYSDBA in FREEPDB1. Recreates every lab user and role from scratch, so each drill starts from the same state.
--   HR   : owns EMP (2 rows)
--   APP  : CREATE SESSION, CREATE PROCEDURE, CREATE VIEW granted directly; SELECT on HR.EMP only through the role
--          EMP_READER; CREATE TABLE only through DB_DEVELOPER_ROLE (the 23ai/26ai developer role)
--   APP2 : CREATE SESSION only (a user APP hands a view to)
whenever sqlerror continue
set feedback off
begin
  for j in (select owner, job_name from dba_scheduler_jobs where owner = 'APP') loop
    dbms_scheduler.drop_job('"' || j.owner || '"."' || j.job_name || '"', force => true);
  end loop;
  for u in (select username from dba_users where username in ('HR','APP','APP2')) loop
    execute immediate 'drop user ' || u.username || ' cascade';
  end loop;
  for r in (select role from dba_roles where role in ('EMP_READER','HR_SCHEMA_READER')) loop
    execute immediate 'drop role ' || r.role;
  end loop;
end;
/
create user hr identified by Hr_Passw0rd1 quota unlimited on users;
grant create session, create table to hr;
create table hr.emp (id number primary key, name varchar2(30), salary number);
insert into hr.emp values (1, 'ann', 5000);
insert into hr.emp values (2, 'bob', 6000);
commit;

create role emp_reader;
grant select on hr.emp to emp_reader;

create user app identified by App_Passw0rd1 quota unlimited on users;
grant create session, create procedure, create view to app;
grant emp_reader to app;
grant db_developer_role to app;

create user app2 identified by App2_Passw0rd1;
grant create session to app2;

set heading off
select 'USERS=' || count(*) from dba_users where username in ('HR','APP','APP2');
select 'APP_ROLES=' || count(*) from dba_role_privs where grantee = 'APP' and granted_role in ('EMP_READER','DB_DEVELOPER_ROLE');
select 'APP_DIRECT_EMP=' || count(*) from dba_tab_privs where grantee = 'APP' and table_name = 'EMP';
select 'APP_DIRECT_CREATE_TABLE=' || count(*) from dba_sys_privs where grantee = 'APP' and privilege = 'CREATE TABLE';
exit
