-- A fixed 25 MB undo tablespace and a 10-second UNDO_RETENTION, for DRILL undo. app.sql switches back to UNDOTBS1.
whenever sqlerror continue
set heading off feedback off pages 0
alter session set container = FREEPDB1;
create undo tablespace undo_small datafile '/opt/oracle/oradata/FREE/FREEPDB1/undo_small.dbf' size 25m reuse autoextend off;
alter system set undo_tablespace = undo_small;
alter system set undo_retention = 10;
select 'UNDO=' || (select value from v$parameter where name = 'undo_tablespace') || ' RET=' ||
       (select value from v$parameter where name = 'undo_retention') from dual;
exit
