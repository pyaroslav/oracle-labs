-- fix.sql <table> <statement suffix> — run as SYSDBA. Runs ALTER INDEX ix.<table>_PK <suffix> (COALESCE,
-- SHRINK SPACE COMPACT, REBUILD ONLINE, ...) and prints elapsed seconds and the redo it generated.
set echo off feedback off verify off heading off pagesize 0 linesize 200 trimspool on
alter session set container = FREEPDB1;
set serveroutput on
declare
  t0 number; rd number;
  function st(p varchar2) return number is v number;
  begin select m.value into v from v$mystat m join v$statname s on s.statistic# = m.statistic#
         where s.name = p; return v; end;
begin
  rd := st('redo size'); t0 := dbms_utility.get_time;
  execute immediate 'alter index ix.&1._pk &2';
  dbms_output.put_line('SECS='||round((dbms_utility.get_time - t0)/100, 2));
  dbms_output.put_line('REDO_MB='||round((st('redo size')-rd)/1048576, 1));
end;
/
exit
