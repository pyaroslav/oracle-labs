set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
select logging from dba_indexes where owner = 'IX' and index_name = 'Q3_PK';
exit
