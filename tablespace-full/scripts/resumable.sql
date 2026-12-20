-- &1 = timeout in seconds. AE_DATA is full; the insert needs another extent.
set timing on feedback on
alter session enable resumable timeout &1 name 'nightly load';
insert into t_ae select level, 'x' from dual connect by level <= 2000;
commit;
exit
