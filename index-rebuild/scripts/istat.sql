-- istat.sql <index> — run as SYSDBA. ANALYZE ... VALIDATE STRUCTURE (the classic rebuild check) and print the
-- INDEX_STATS row as KEY=VALUE signals: height, leaf blocks, leaf rows, deleted leaf rows, % deleted, % used.
set echo off feedback off verify off heading off pagesize 0 linesize 200 trimspool on
alter session set container = FREEPDB1;
analyze index ix.&1 validate structure;
select 'HEIGHT='||height||' LF_BLKS='||lf_blks||' LF_ROWS='||lf_rows||' DEL_LF_ROWS='||del_lf_rows
       ||' DEL_PCT='||round(100*del_lf_rows/nullif(lf_rows,0))||' PCT_USED='||pct_used from index_stats;
exit
