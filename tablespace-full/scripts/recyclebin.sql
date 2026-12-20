-- &1 = before | after
set feedback off heading off pages 0 lines 200 serveroutput on
whenever sqlerror continue
begin
  if '&1' = 'before' then
    execute immediate 'create table archive_2025 (id number, pad char(1000)) tablespace rb_data';
    for i in 1..60 loop execute immediate 'insert into archive_2025 select level, ''x'' from dual connect by level <= 100'; commit; end loop;
    execute immediate 'drop table archive_2025';
  end if;
end;
/
select 'BIN='||count(*)||chr(10)||'BIN_MB='||nvl(round(sum(space) * 8 / 1024, 1), 0) from user_recyclebin where original_name = 'ARCHIVE_2025';
begin
  if '&1' = 'after' then
    begin
      execute immediate 'flashback table archive_2025 to before drop';
      dbms_output.put_line('FLASHBACK=OK');
    exception when others then dbms_output.put_line('FLASHBACK='||sqlerrm);
    end;
  end if;
end;
/
exit
