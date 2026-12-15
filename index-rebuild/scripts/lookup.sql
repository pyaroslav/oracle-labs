-- lookup.sql <table> — run as SYSDBA. 2,000 single-key lookups through the K index (odd ids only, which survive
-- every delete in this lab); prints consistent gets per lookup (V$MYSTAT delta, second pass so caching and block
-- cleanout don't skew it).
set echo off feedback off verify off heading off pagesize 0 linesize 200 trimspool on
alter session set container = FREEPDB1;
set serveroutput on
declare
  type nt is table of number; ks nt;
  n number; g0 number; g1 number; tot number;
  function gets return number is v number;
  begin select m.value into v from v$mystat m join v$statname s on s.statistic# = m.statistic#
         where s.name = 'consistent gets'; return v; end;
  procedure pass is begin
    tot := 0;
    for i in 0 .. 1999 loop
      execute immediate 'select /*+ index(t) */ count(pad) from ix.&1 t where k = :k' into n using ks(i+1);
      tot := tot + n;
    end loop;
  end;
begin
  select ora_hash(2*(level-1)*249+1, 999999999, 7) bulk collect into ks from dual connect by level <= 2000;
  pass; g0 := gets; pass; g1 := gets;
  dbms_output.put_line('FOUND='||tot);
  dbms_output.put_line('GETS_PER_LOOKUP='||round((g1-g0)/2000, 2));
end;
/
exit
