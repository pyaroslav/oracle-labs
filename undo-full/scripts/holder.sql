-- The forgotten transaction: updates &1 rows and sits on them, uncommitted, for &2 seconds, then rolls back.
set feedback off verify off
update t set pad = rpad('h', 200, 'h') where id <= &1;
exec dbms_session.sleep(&2)
rollback;
exit
