-- queue.sql — run as SYSDBA. Three identical queue-style tables Q1..Q3: ids come from an ever-increasing counter,
-- so every insert lands at the right-hand edge of the primary-key index. 1,000,000 rows are loaded, then the
-- "processed" rows are deleted from the left (oldest 900,000 ids) EXCEPT 1 in 100 stragglers that never get
-- processed (stuck/errored messages), then 900,000 new rows arrive on the right. Deterministic.
set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
whenever sqlerror exit failure
begin
  for t in 1 .. 3 loop
    begin execute immediate 'drop table ix.q'||t||' purge'; exception when others then null; end;
    execute immediate 'create table ix.q'||t||' (id number constraint q'||t||'_pk primary key using index tablespace users, status varchar2(10), payload varchar2(30)) tablespace users';
    execute immediate 'insert into ix.q'||t||' select level, ''NEW'', ''msg '' || level from dual connect by level <= 1000000';
    commit;
    execute immediate 'delete from ix.q'||t||' where id <= 900000 and mod(id, 100) <> 0';
    commit;
    execute immediate 'insert into ix.q'||t||' select level + 1000000, ''NEW'', ''msg '' || level from dual connect by level <= 900000';
    commit;
  end loop;
end;
/
exit
