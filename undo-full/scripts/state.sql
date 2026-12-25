-- Undo state as KEY=value lines.
set heading off feedback off pages 0 lines 250
alter session set container=FREEPDB1;
select 'UNDO='||value from v$parameter where name = 'undo_tablespace';
select 'FILE_MB='||round(bytes/1048576)||chr(10)||'MAX_MB='||round(maxbytes/1048576)||chr(10)||'AUTOEXT='||autoextensible
  from dba_data_files where tablespace_name = (select value from v$parameter where name = 'undo_tablespace');
select 'RETENTION='||retention from dba_tablespaces where tablespace_name = (select value from v$parameter where name = 'undo_tablespace');
select 'EXT_'||status||'='||round(sum(bytes)/1048576,1) from dba_undo_extents
 where tablespace_name = (select value from v$parameter where name = 'undo_tablespace') group by status;
select 'TXNS='||count(*) from v$transaction;
select 'NOSPACE='||sum(nospaceerrcnt)||chr(10)||'SSOLD='||sum(ssolderrcnt)||chr(10)||'UNXPSTEAL='||sum(unxpstealcnt)
  ||chr(10)||'EXPSTEAL='||sum(expstealcnt) from v$undostat;
select 'TUNED='||tuned_undoretention from v$undostat where end_time = (select max(end_time) from v$undostat);
exit
