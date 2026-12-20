-- AUTOEXTEND ON, MAXSIZE UNLIMITED, on a 48 MB filesystem.
set feedback off
create table t_disk (id number, pad char(1000)) tablespace disk_data;
begin for i in 1..10000 loop insert into t_disk select level, 'x' from dual connect by level <= 100; commit; end loop; end;
/
exit
