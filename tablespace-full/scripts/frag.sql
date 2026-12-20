-- &1 = FRAG_DATA (AUTOALLOCATE) or UNI_DATA (UNIFORM 64K). Fill with one-extent tables, drop every other one, then
-- grow one table into the holes.
set feedback off heading off pages 0 lines 200
declare n int := 0; begin
  for i in 1..400 loop
    begin
      execute immediate 'create table &2'||i||' (id number) segment creation immediate tablespace &1';
      n := i;
    exception when others then exit; end;
  end loop;
  for i in 1..n loop if mod(i, 2) = 0 then execute immediate 'drop table &2'||i||' purge'; end if; end loop;
end;
/
select 'HOLES='||count(*)||chr(10)||'FREE_MB='||round(sum(bytes)/1048576, 1)||chr(10)||'MAX_KB='||round(max(bytes)/1024)
  from user_free_space where tablespace_name = upper('&1');
create table &2._big (id number, pad char(1000)) tablespace &1;
begin for i in 1..10000 loop insert into &2._big select level, 'x' from dual connect by level <= 100; commit; end loop; end;
/
select 'GREW_MB='||round(bytes/1048576, 1) from user_segments where segment_name = upper('&2._big');
select 'HOLES_AFTER='||count(*) from user_free_space where tablespace_name = upper('&1');
exit
