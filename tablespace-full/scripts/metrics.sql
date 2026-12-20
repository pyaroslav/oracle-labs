-- What the usual checks say about each tablespace that just failed.
set heading off feedback off pages 0 lines 250
alter session set container=FREEPDB1;
select 'M_'||m.tablespace_name||'='||round(m.used_percent)||'|'||round(m.tablespace_size * 8 / 1024)
  from dba_tablespace_usage_metrics m where m.tablespace_name in ('AE_DATA','DISK_DATA','FRAG_DATA','LOB_DATA','BIG_SF','BIG_BF');
select 'F_'||tablespace_name||'='||round(sum(bytes)/1048576, 1)||'|'||round(max(bytes)/1024)
  from dba_free_space where tablespace_name in ('AE_DATA','DISK_DATA','FRAG_DATA','LOB_DATA') group by tablespace_name;
select 'D_'||tablespace_name||'='||round(sum(bytes)/1048576)||'|'||round(sum(maxbytes)/1048576)
  from dba_data_files where tablespace_name in ('AE_DATA','DISK_DATA','FRAG_DATA','LOB_DATA','BIG_SF','BIG_BF') group by tablespace_name;
exit
