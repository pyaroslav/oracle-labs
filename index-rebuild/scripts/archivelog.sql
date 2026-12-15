-- archivelog.sql — run as SYSDBA. Restart into ARCHIVELOG mode (archived logs go to the default location inside
-- the container), so REBUILD/COALESCE redo is what a production database would generate.
whenever sqlerror exit failure
shutdown immediate
startup mount
alter database archivelog;
alter database open;
alter pluggable database all open;
exit
