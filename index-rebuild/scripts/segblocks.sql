-- segblocks.sql <index> — run as SYSDBA. Blocks allocated to the index segment.
set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
select blocks from dba_segments where owner = 'IX' and segment_name = '&1';
exit
