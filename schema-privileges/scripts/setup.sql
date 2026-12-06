-- Run as SYSDBA in FREEPDB1. Recreates every lab user and role from scratch, so each drill starts from the same state.
--   HR        : the schema owner; EMPLOYEES and SALARIES; only CREATE SESSION/TABLE/VIEW/SEQUENCE/PROCEDURE/MV
--   APP       : SELECT ANY TABLE ON SCHEMA HR (granted by SYS)
--   REPORTING : SELECT on HR.EMPLOYEES only (a per-object grant, made by HR)
--   RO        : READ ANY TABLE ON SCHEMA HR
--   RL        : the role HR_READER, which has SELECT ANY TABLE ON SCHEMA HR
whenever sqlerror continue
set feedback off
begin
  for u in (select username from dba_users where username in ('HR','APP','REPORTING','RO','RL')) loop
    execute immediate 'drop user ' || u.username || ' cascade';
  end loop;
  for r in (select role from dba_roles where role = 'HR_READER') loop
    execute immediate 'drop role ' || r.role;
  end loop;
end;
/
create user hr identified by Hr_Passw0rd1 quota unlimited on users;
grant create session, create table, create view, create sequence, create procedure, create materialized view to hr;
create user app identified by App_Passw0rd1;
grant create session, create view, create procedure to app;
create user reporting identified by Rep_Passw0rd1;
grant create session, create view, create procedure to reporting;
create user ro identified by Ro_Passw0rd1;
grant create session to ro;
create user rl identified by Rl_Passw0rd1;
grant create session, create view, create procedure to rl;
create role hr_reader;

create table hr.employees (id number primary key, name varchar2(30), dept varchar2(10));
create table hr.salaries (emp_id number, salary number);
insert into hr.employees values (1, 'ann', 'ops');
insert into hr.employees values (2, 'bob', 'dev');
insert into hr.salaries values (1, 100);
commit;

grant select any table on schema hr to app;
grant read any table on schema hr to ro;
grant select any table on schema hr to hr_reader;
grant hr_reader to rl;

create or replace directory lab_dp as '/opt/oracle/oradata/dp';

set heading off
select 'USERS=' || count(*) from dba_users where username in ('HR','APP','REPORTING','RO','RL');
select 'SCHEMA_PRIVS=' || count(*) from dba_schema_privs where schema = 'HR';
exit
