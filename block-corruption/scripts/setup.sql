-- Run as SYSDBA (bequeath) in the CDB root. Recreates the lab state from scratch, so each drill starts the same way:
--   FORCE LOGGING off for the CDB and for FREEPDB1 (the default), a tablespace LAB in its own datafile,
--   APP.ORDERS (5000 rows, primary key) in it. The datafile is backed up by run.sh after this script.
whenever sqlerror continue
set feedback off heading off pages 0 lines 200
alter database no force logging;
alter session set container = FREEPDB1;
alter pluggable database disable force logging;
begin
  for f in (select file_id from dba_data_files where tablespace_name = 'LAB' and online_status <> 'ONLINE') loop
    execute immediate 'alter database datafile ' || f.file_id || ' online';
  end loop;
end;
/
drop user app cascade;
drop tablespace lab including contents and datafiles;
create tablespace lab datafile '/opt/oracle/oradata/FREE/FREEPDB1/lab01.dbf' size 50m;
create user app identified by App_Passw0rd1 default tablespace lab quota unlimited on lab;
grant create session, create table to app;
create table app.orders (id number primary key, note varchar2(100)) tablespace lab;
insert into app.orders select level, rpad('order ' || level, 100, 'x') from dual connect by level <= 5000;
commit;
select 'FILE=' || file_id from dba_data_files where tablespace_name = 'LAB';
select 'ORDERS=' || count(*) from app.orders;
select 'PDB_FORCE=' || force_logging from dba_pdbs;
alter session set container = CDB$ROOT;
select 'CDB_FORCE=' || force_logging from v$database;
select 'LOG_MODE=' || log_mode from v$database;
exit
