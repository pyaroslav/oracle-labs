-- APP.ORDERS (200,000 rows) and APP.SHIPMENTS (1,000 rows), both with the (ALL) COLUMNS supplemental logging the
-- Debezium documentation asks for, plus the Debezium signal table. ORDERS is exported first, so SHIPMENTS is the
-- table that is still waiting its turn while ORDERS is being read.
whenever sqlerror continue
set heading off feedback off pages 0
alter session set container = FREEPDB1;
begin  -- end any session left from an earlier run
  for s in (select sid, serial# from v$session where username = 'APP') loop
    execute immediate 'alter system kill session ''' || s.sid || ',' || s.serial# || ''' immediate';
  end loop;
end;
/
alter system set undo_tablespace = undotbs1;
alter system set undo_retention = 900;
drop user app cascade;
create user app identified by App_Passw0rd1 quota unlimited on users;
grant create session, create table to app;
create table app.orders (
  id       number(10) primary key,
  customer varchar2(40) not null,
  status   varchar2(12),
  pad      varchar2(200));
insert /*+ append */ into app.orders
  select level, 'CUST' || mod(level, 1000), 'NEW', rpad('x', 200, 'x') from dual connect by level <= 200000;
commit;
create table app.shipments (
  id       number(10) primary key,
  order_id number(10),
  status   varchar2(12));
insert into app.shipments select level, level, 'NEW' from dual connect by level <= 1000;
commit;
create table app.debezium_signal (id varchar2(42) primary key, type varchar2(32) not null, data varchar2(2048));
alter table app.orders          add supplemental log data (all) columns;
alter table app.shipments       add supplemental log data (all) columns;
alter table app.debezium_signal add supplemental log data (all) columns;
grant insert, delete on app.debezium_signal to c##dbzuser;
select 'ROWS=' || (select count(*) from app.orders) || ' SHIP=' || (select count(*) from app.shipments) from dual;
exit
