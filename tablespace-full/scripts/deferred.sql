-- CREATE TABLE in a full tablespace (AE_DATA is at its MAXSIZE after the messages drill), then the first row.
set feedback on
create table t_later (id number, pad char(1000)) tablespace ae_data;
insert into t_later values (1, 'a');
exit
