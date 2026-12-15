-- setup.sql — run as SYSDBA. Schema IX in FREEPDB1 with two identical 1,000,000-row tables, R1 and R2, each with
-- an index on a scattered (hash-distributed) key K. The index is created BEFORE the rows are inserted, so it grows
-- the way a real OLTP index does: by leaf-block splits, not by one compact CREATE INDEX. Keys are deterministic
-- (ORA_HASH), so every run builds the same data. Demo data is generic and invented.
set echo off feedback off verify off heading off pagesize 0
alter session set container = FREEPDB1;
whenever sqlerror continue
drop user ix cascade;
whenever sqlerror exit failure
create user ix identified by "Ix_Passw0rd1" quota unlimited on users;
grant create session, create table, create sequence to ix;
create table ix.r1 (id number not null, k number not null, pad varchar2(30)) tablespace users;
create table ix.r2 (id number not null, k number not null, pad varchar2(30)) tablespace users;
create index ix.r1_k on ix.r1 (k) tablespace users;
create index ix.r2_k on ix.r2 (k) tablespace users;
insert into ix.r1 select level, ora_hash(level, 999999999, 7), 'row ' || level from dual connect by level <= 1000000;
commit;
insert into ix.r2 select id, k, pad from ix.r1 order by id;
commit;
exit
