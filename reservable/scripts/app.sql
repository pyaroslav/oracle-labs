-- APP schema: the same stock table twice, once with a normal QTY column and once with QTY RESERVABLE.
--   STOCK_PLAIN  qty NUMBER            check (qty >= 0)
--   STOCK_RES    qty NUMBER RESERVABLE check (qty >= 0)   -- 26ai creates SYS_RESERVJRNL_<object id> for it
-- Both have (ALL) COLUMNS supplemental logging, as the Debezium documentation asks.
whenever sqlerror continue
set heading off feedback off pages 0 lines 200
alter session set container = FREEPDB1;
begin  -- end any session left from an earlier run
  for s in (select sid, serial# from v$session where username = 'APP') loop
    execute immediate 'alter system kill session ''' || s.sid || ',' || s.serial# || ''' immediate';
  end loop;
end;
/
drop user app cascade;
create user app identified by App_Passw0rd1 quota unlimited on users;
grant create session, create table to app;
grant select on v_$mystat to app;
grant select on v_$statname to app;
create table app.stock_plain (
  id   number(10) primary key,
  name varchar2(20),
  qty  number(10) constraint stock_plain_qty_ck check (qty >= 0));
create table app.stock_res (
  id   number(10) primary key,
  name varchar2(20),
  qty  number(10) reservable constraint stock_res_qty_ck check (qty >= 0));
alter table app.stock_plain add supplemental log data (all) columns;
alter table app.stock_res add supplemental log data (all) columns;
insert into app.stock_plain values (1, 'widget', 100000);
insert into app.stock_plain values (2, 'gadget', 5);
insert into app.stock_res   values (1, 'widget', 100000);
insert into app.stock_res   values (2, 'gadget', 5);
commit;
select 'TABLES=' || count(*) from dba_tables where owner = 'APP' and table_name in ('STOCK_PLAIN', 'STOCK_RES');
select 'JOURNAL=' || table_name from dba_tables where owner = 'APP' and table_name like 'SYS\_RESERVJRNL\_%' escape '\';
select 'RESERVABLE=' || column_name from dba_tab_cols where owner = 'APP' and table_name = 'STOCK_RES' and reservable_column = 'YES';
exit
