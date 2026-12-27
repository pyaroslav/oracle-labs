-- (Re)creates the lab's tablespaces, user and reader in FREEPDB1.
--   U64K / U1M / U8M : locally managed, UNIFORM extents of 64 KB / 1 MB / 8 MB, so the extent layout is the same on
--                      every run (an AUTOALLOCATE tablespace picks extent sizes itself)
--   APP              : owns the tables, the SIG control table and the SLOW_READ procedure
whenever sqlerror exit failure
set serveroutput on feedback off heading off pages 0
alter session set container=FREEPDB1;
begin
  for u in (select username from dba_users where username = 'APP') loop
    execute immediate 'drop user app cascade';
  end loop;
  for t in (select tablespace_name from dba_tablespaces where tablespace_name in ('U64K', 'U1M', 'U8M')) loop
    execute immediate 'drop tablespace ' || t.tablespace_name || ' including contents and datafiles';
  end loop;
end;
/
create tablespace u64k datafile '/opt/oracle/oradata/FREE/FREEPDB1/u64k01.dbf' size 200m autoextend on next 50m uniform size 64k;
create tablespace u1m  datafile '/opt/oracle/oradata/FREE/FREEPDB1/u1m01.dbf'  size 200m autoextend on next 50m uniform size 1m;
create tablespace u8m  datafile '/opt/oracle/oradata/FREE/FREEPDB1/u8m01.dbf'  size 300m autoextend on next 50m uniform size 8m;
create user app identified by User_Passw0rd1 default tablespace users
  quota unlimited on users quota unlimited on u64k quota unlimited on u1m quota unlimited on u8m;
grant db_developer_role, flashback any table to app;
grant execute on dbms_flashback to app;
grant select on v_$mystat to app;
grant select on v_$statname to app;
grant select on v_$session to app;
create table app.sig (k varchar2(10)) tablespace users;

-- The reader: open the query, fetch p_first rows one at a time, then mark the session 'paused' and wait until the
-- driver has run its DDL (a row in SIG), then fetch the rest. It reports the rows it got, how many were the original
-- 'x' rows and how many were new 'z' rows loaded by the DDL step, and whether its blocks came by direct path or
-- through the buffer cache.
create or replace procedure app.slow_read(p_sql varchar2, p_first pls_integer) is
  c sys_refcursor; v varchar2(4000); n pls_integer := 0; x pls_integer := 0; z pls_integer := 0;
  d0 number; c0 number; w pls_integer := 0; go pls_integer;
  function st(nm varchar2) return number is r number;
  begin
    select m.value into r from v$mystat m join v$statname s on s.statistic# = m.statistic# where s.name = nm;
    return r;
  end;
  procedure rep(tag varchar2) is
  begin
    dbms_output.put_line('READ=' || tag || '|' || n || '|' || x || '|' || z || '|' ||
      (st('physical reads direct') - d0) || '|' || (st('physical reads cache') - c0));
  end;
begin
  dbms_application_info.set_module('slow_read', 'reading');
  d0 := st('physical reads direct'); c0 := st('physical reads cache');
  open c for p_sql;
  loop
    fetch c into v;
    exit when c%notfound;
    n := n + 1;
    if trim(v) = 'z' then z := z + 1; else x := x + 1; end if;
    if n = p_first then
      dbms_application_info.set_action('paused');
      loop
        select count(*) into go from sig where k = 'go';
        exit when go > 0 or w > 600;
        dbms_session.sleep(0.2); w := w + 1;
      end loop;
      dbms_application_info.set_action('reading');
    end if;
  end loop;
  close c;
  rep('OK');
exception when others then
  rep('ERR ' || sqlerrm);
end;
/
select 'VERSION='||version_full from v$instance;
select 'CACHE_MB='||round(bytes/1048576) from v$sgainfo where name = 'Buffer Cache Size';
exit
