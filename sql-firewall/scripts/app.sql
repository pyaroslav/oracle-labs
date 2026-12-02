-- APP schema + the SQL Firewall administrator, from scratch. Run as SYSDBA in the CDB root.
--   APP    the application user: ORDERS (1,000 rows) and the procedure MARK_PAID
--   FWADM  holds SQL_FIREWALL_ADMIN and runs every DBMS_SQL_FIREWALL call
-- Any capture, allow list and log of an earlier run for APP is dropped first; SQL Firewall itself is left enabled.
whenever sqlerror continue
set heading off feedback off pages 0 lines 200 serveroutput on
alter session set container = FREEPDB1;
begin  -- end any session left from an earlier run
  for s in (select sid, serial# from v$session where username in ('APP', 'FWADM')) loop
    execute immediate 'alter system kill session ''' || s.sid || ',' || s.serial# || ''' immediate';
  end loop;
end;
/
begin
  for l in (select username from dba_sql_firewall_allow_lists) loop
    begin dbms_sql_firewall.disable_allow_list(l.username); exception when others then null; end;
    dbms_sql_firewall.drop_allow_list(l.username);
  end loop;
  for c in (select username from dba_sql_firewall_captures) loop
    begin dbms_sql_firewall.stop_capture(c.username); exception when others then null; end;
    dbms_sql_firewall.drop_capture(c.username);
  end loop;
  dbms_sql_firewall.purge_log;
  dbms_sql_firewall.exclude(dbms_sql_firewall.scheduler_job);
exception when others then dbms_output.put_line('cleanup: ' || sqlerrm);
end;
/
drop user app cascade;
drop user fwadm cascade;
create user app identified by App_Passw0rd1 quota unlimited on users;
grant create session, create table, create procedure, create job to app;
create user fwadm identified by Fw_Passw0rd1;
grant create session, sql_firewall_admin to fwadm;
create table app.orders (
  id       number primary key,
  customer varchar2(30),
  amount   number(10,2),
  status   varchar2(10));
insert into app.orders select level, 'cust' || mod(level, 50), level * 10, 'NEW' from dual connect by level <= 1000;
commit;
create or replace procedure app.mark_paid(p_id number) as
begin
  update app.orders set status = 'PAID' where id = p_id;
end;
/
select 'ROWS=' || count(*) from app.orders;
exit
