-- (Re)creates the lab's two tablespaces in FREEPDB1 and the users the drills start from.
--   DATA : 300 MB, AUTOEXTEND OFF (big enough that only quota, never free space, stops a drill)
--   HIST : 100 MB, AUTOEXTEND OFF (where new interval partitions go)
-- Users are created by the drills themselves; this script only removes any left from an earlier run.
whenever sqlerror exit failure
set serveroutput on feedback off heading off pages 0
alter session set container=FREEPDB1;
begin
  for u in (select username from dba_users
             where username in ('DEV','RES','APP','FRESH','EXT','SALES','SRC','IMP1','IMP2','IMP3','IMP4','ETL')) loop
    execute immediate 'drop user ' || u.username || ' cascade';
  end loop;
  for t in (select tablespace_name from dba_tablespaces where tablespace_name in ('DATA', 'HIST')) loop
    execute immediate 'drop tablespace ' || t.tablespace_name || ' including contents and datafiles';
  end loop;
end;
/
create tablespace data datafile '/opt/oracle/oradata/FREE/FREEPDB1/data01.dbf' size 300m autoextend off;
create tablespace hist datafile '/opt/oracle/oradata/FREE/FREEPDB1/hist01.dbf' size 100m autoextend off;
create or replace directory lab_dp as '/tmp';
select 'DEFERRED='||value from v$parameter where name = 'deferred_segment_creation';
select 'VERSION='||version_full from v$instance;
exit
