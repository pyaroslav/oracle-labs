-- grow.sql <table> <id offset> — run as SYSDBA. Inserts 500,000 NEW rows (ids offset+1..offset+500,000, new scattered keys) into
-- the table and prints what the index maintenance cost: leaf-block splits, redo, elapsed seconds.
set echo off feedback off verify off heading off pagesize 0 linesize 200 trimspool on
alter session set container = FREEPDB1;
set serveroutput on
declare
  t0 number; s1 number; s2 number; rd number;
  function st(p varchar2) return number is v number;
  begin select m.value into v from v$mystat m join v$statname s on s.statistic# = m.statistic#
         where s.name = p; return v; end;
  procedure show(p varchar2, tag varchar2, b number) is begin dbms_output.put_line(tag||'='||(st(p)-b)); end;
begin
  s1 := st('leaf node splits'); s2 := st('leaf node 90-10 splits'); rd := st('redo size'); t0 := dbms_utility.get_time;
  execute immediate 'insert into ix.&1 select level + &2, ora_hash(level + &2, 999999999, 7), ''row '' || level from dual connect by level <= 500000';
  commit;
  dbms_output.put_line('SECS='||round((dbms_utility.get_time - t0)/100, 1));
  show('leaf node splits', 'LEAF_SPLITS', s1);
  show('leaf node 90-10 splits', 'SPLITS_90_10', s2);
  dbms_output.put_line('REDO_MB='||round((st('redo size')-rd)/1048576, 1));
end;
/
exit
