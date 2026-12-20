-- A new table in the same tablespace grows past the free space.
set feedback off heading off pages 0
create table t_new (id number, pad char(1000)) tablespace rb_data;
begin for i in 1..10000 loop insert into t_new select level, 'x' from dual connect by level <= 100; commit; end loop; end;
/
select 'NEW_MB='||round(bytes/1048576, 1) from user_segments where segment_name = 'T_NEW';
exit
