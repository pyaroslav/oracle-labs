-- qscan.sql <table> — run as SYSDBA. The query a queue reader runs: the oldest unprocessed rows, by primary key
-- (ids 1..900,000 — only the 9,000 stragglers are left there). Prints rows found and consistent gets (second run).
set echo off feedback off verify off heading off pagesize 0 linesize 200 trimspool on
alter session set container = FREEPDB1;
set serveroutput on
declare
  n number; g0 number; g1 number;
  function gets return number is v number;
  begin select m.value into v from v$mystat m join v$statname s on s.statistic# = m.statistic#
         where s.name = 'consistent gets'; return v; end;
begin
  execute immediate 'select /*+ index(q) */ count(*) from ix.&1 q where id between 1 and 900000' into n;
  g0 := gets;
  execute immediate 'select /*+ index(q) */ count(*) from ix.&1 q where id between 1 and 900000' into n;
  g1 := gets;
  dbms_output.put_line('ROWS='||n);
  dbms_output.put_line('GETS='||(g1-g0));
end;
/
exit
