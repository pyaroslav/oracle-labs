-- Tablespaces for each drill, all SMALLFILE on purpose (this image's DEFAULT_TBS_TYPE is BIGFILE), and user APP.
whenever sqlerror exit failure
alter session set container=FREEPDB1;
create smallfile tablespace ae_data   datafile '/opt/oracle/oradata/FREE/FREEPDB1/ae01.dbf'   size 5m  autoextend on next 1m maxsize 12m;
create smallfile tablespace ix_data   datafile '/opt/oracle/oradata/FREE/FREEPDB1/ix01.dbf'   size 5m  autoextend on next 1m maxsize 12m;
create smallfile tablespace lob_data  datafile '/opt/oracle/oradata/FREE/FREEPDB1/lob01.dbf'  size 12m autoextend off;
create smallfile tablespace big_sf    datafile '/opt/oracle/oradata/FREE/FREEPDB1/bsf01.dbf'  size 10m autoextend on maxsize unlimited;
create bigfile   tablespace big_bf    datafile '/opt/oracle/oradata/FREE/FREEPDB1/bbf01.dbf'  size 10m autoextend on maxsize unlimited;
create smallfile tablespace disk_data datafile '/u02/smallfs/disk01.dbf'                      size 8m  autoextend on next 4m maxsize unlimited;
create smallfile tablespace frag_data datafile '/opt/oracle/oradata/FREE/FREEPDB1/frag01.dbf' size 16m autoextend off;
create smallfile tablespace uni_data  datafile '/opt/oracle/oradata/FREE/FREEPDB1/uni01.dbf'  size 16m autoextend off
  extent management local uniform size 64k;
create smallfile tablespace rb_data   datafile '/opt/oracle/oradata/FREE/FREEPDB1/rb01.dbf'   size 12m autoextend off;
create smallfile tablespace q_data    datafile '/opt/oracle/oradata/FREE/FREEPDB1/q01.dbf'    size 10m;
create user app identified by "App_Passw0rd1" default tablespace ae_data;
alter user app quota unlimited on ae_data quota unlimited on ix_data quota unlimited on lob_data quota unlimited on disk_data
  quota unlimited on frag_data quota unlimited on uni_data quota unlimited on rb_data quota 2m on q_data;
grant create session, create table, create procedure, resumable to app;
exit
