-- q3relog.sql — put the index back to LOGGING (and take a backup afterwards in real life).
set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
alter index ix.q3_pk logging;
exit
