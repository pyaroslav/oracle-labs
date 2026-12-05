-- run as SYS in FREEPDB1: lets APP read its own transaction's undo record count
alter session set container = FREEPDB1;
grant select on sys.v_$transaction to app;
grant select on sys.v_$session to app;
exit
