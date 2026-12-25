set heading off feedback off pages 0 lines 250
alter session set container=FREEPDB1;
select 'R_STATUS='||status||chr(10)||'R_ERR='||error_number from dba_resumable where user_id = (select user_id from dba_users where username = 'APP');
exit
