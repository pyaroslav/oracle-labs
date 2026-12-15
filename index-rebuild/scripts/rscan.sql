-- rscan.sql <table> — run as SYSDBA. Two index-only reads of the K index, consistent gets from V$MYSTAT (second
-- run): a range scan over 10% of the key space, and an index fast full scan of the whole index.
set echo off feedback off verify off heading off pagesize 0 linesize 200 trimspool on
alter session set container = FREEPDB1;
set serveroutput on
declare
  n number; g0 number; g1 number; g2 number;
  function gets return number is v number;
  begin select m.value into v from v$mystat m join v$statname s on s.statistic# = m.statistic#
         where s.name = 'consistent gets'; return v; end;
begin
  execute immediate 'select /*+ index(t) */ count(*) from ix.&1 t where k between 0 and 99999999' into n;
  execute immediate 'select /*+ index_ffs(t) */ count(*) from ix.&1 t where k >= 0' into n;
  g0 := gets;
  execute immediate 'select /*+ index(t) */ count(*) from ix.&1 t where k between 0 and 99999999' into n;
  g1 := gets;
  dbms_output.put_line('RANGE_ROWS='||n);
  execute immediate 'select /*+ index_ffs(t) */ count(*) from ix.&1 t where k >= 0' into n;
  g2 := gets;
  dbms_output.put_line('RANGE_GETS='||(g1-g0));
  dbms_output.put_line('FFS_GETS='||(g2-g1));
end;
/
exit
