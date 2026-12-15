-- delete.sql — run as SYSDBA. Deletes 50% of R1 and R2 (every even id) and commits.
set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
whenever sqlerror exit failure
delete from ix.r1 where mod(id, 2) = 0;
delete from ix.r2 where mod(id, 2) = 0;
commit;
exit
