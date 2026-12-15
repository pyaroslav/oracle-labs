-- rebuild_r2.sql — run as SYSDBA. What the classic rule prescribes: rebuild the index with 50% deleted leaf rows.
set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
whenever sqlerror exit failure
alter index ix.r2_k rebuild;
exit
