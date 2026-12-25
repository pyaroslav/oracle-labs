-- Builds a fresh 30 MB fixed-size undo tablespace in FREEPDB1 (UNDO_A or UNDO_B, whichever doesn't exist), switches the
-- PDB to it, drops the other one if it can, and (re)creates user APP with a 200,000-row table.
whenever sqlerror exit failure
set serveroutput on feedback off
alter session set container=FREEPDB1;
-- 60 s instead of the default 900 s, so the drills that wait for undo to expire take a minute, not 15.
alter system set undo_retention = 60;
declare
  nxt varchar2(30); n number;
begin
  select count(*) into n from dba_tablespaces where tablespace_name = 'UNDO_A';
  if n = 0 then nxt := 'UNDO_A';
  else
    select count(*) into n from dba_tablespaces where tablespace_name = 'UNDO_B';
    if n > 0 then raise_application_error(-20001, 'UNDO_A and UNDO_B both exist: run ./run.sh destroy, then up'); end if;
    nxt := 'UNDO_B';
  end if;
  execute immediate 'create undo tablespace ' || nxt || ' datafile ''/opt/oracle/oradata/FREE/FREEPDB1/'
    || lower(nxt) || '01.dbf'' size 30m autoextend off';
  execute immediate 'alter system set undo_tablespace = ' || nxt;
  for t in (select tablespace_name from dba_tablespaces
             where contents = 'UNDO' and tablespace_name in ('UNDO_A', 'UNDO_B') and tablespace_name <> nxt) loop
    begin
      execute immediate 'drop tablespace ' || t.tablespace_name || ' including contents and datafiles';
    exception when others then dbms_output.put_line('   (old ' || t.tablespace_name || ' still in use: ' || sqlerrm || ')');
    end;
  end loop;
  dbms_output.put_line('UNDO=' || nxt);
end;
/
begin execute immediate 'drop user app cascade'; exception when others then if sqlcode != -1918 then raise; end if; end;
/
create user app identified by App_Passw0rd1 default tablespace users quota unlimited on users;
grant create session, create table, resumable to app;
grant select on v_$transaction to app;
grant select on v_$session to app;
create table app.t as select level id, rpad('x', 200, 'x') pad from dual connect by level <= 200000;
exit
