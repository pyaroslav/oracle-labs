-- One table, one index, one LOB, one quota: what each says when it runs out.
set feedback off
create table t_ae (id number, pad char(1000)) tablespace ae_data;
create table t_ix (id number, pad varchar2(1000)) tablespace ix_data;
create index t_ix_pad on t_ix (pad, id) tablespace ix_data;
create table t_lob (id number, body clob) tablespace lob_data lob (body) store as securefile (tablespace lob_data);
create table t_q (id number, pad char(1000)) tablespace q_data;
prompt == TABLE
begin for i in 1..10000 loop insert into t_ae select level, 'x' from dual connect by level <= 100; commit; end loop; end;
/
prompt == INDEX
begin for i in 1..10000 loop insert into t_ix select level, rpad('x', 1000, 'x') from dual connect by level <= 100; commit; end loop; end;
/
prompt == LOB
declare c clob := rpad('y', 32000, 'y'); begin for i in 1..100000 loop insert into t_lob values (i, c); commit; end loop; end;
/
prompt == QUOTA
insert into t_q select level, 'x' from dual connect by level <= 5000;
exit
