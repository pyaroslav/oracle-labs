-- Runs as LABUSER in FREEPDB1. One table, one index, three workload procedures. The "good" plan uses the index; the
-- lab makes the index INVISIBLE for the "bad" period, so the same statement switches to a full scan.
whenever sqlerror exit failure
set serveroutput on feedback off
begin
  for t in (select table_name from user_tables where table_name = 'CMP_ORDERS') loop
    execute immediate 'drop table cmp_orders purge';
  end loop;
end;
/
create table cmp_orders as
  select level order_id, mod(level, 5000) + 1 customer_id, round(dbms_random.value(1, 500), 2) amount,
         rpad('x', 100, 'x') pad
    from dual connect by level <= 400000;
create index cmp_orders_cust_ix on cmp_orders (customer_id);
exec dbms_stats.gather_table_stats(user, 'CMP_ORDERS')

-- POOL: one worker that never stops, like a busy connection-pool thread or a queue consumer. Runs for p_secs.
create or replace procedure cmp_pool(p_secs number) as
  v number; n number := 0; t0 number := dbms_utility.get_time;
begin
  while dbms_utility.get_time - t0 < p_secs * 100 loop
    select sum(amount) into v from cmp_orders where customer_id = mod(n, 5000) + 1;
    n := n + 1;
  end loop;
  dbms_output.put_line('EXECS=' || n);
end;
/
-- BATCH: a fixed amount of work (p_n executions of the same statement), then idle until the window is over.
create or replace procedure cmp_batch(p_n number, p_window number) as
  v number; t0 number := dbms_utility.get_time;
begin
  for n in 0 .. p_n - 1 loop
    select sum(amount) into v from cmp_orders where customer_id = mod(n, 5000) + 1;
  end loop;
  dbms_output.put_line('BUSY_CS=' || (dbms_utility.get_time - t0));
  dbms_session.sleep(greatest(0, p_window - (dbms_utility.get_time - t0) / 100));
end;
/
-- LITERALS: the same query built with literals, every text unique (an app that doesn't use binds).
create or replace procedure cmp_literals(p_secs number, p_tag number) as
  v number; n number := 0; t0 number := dbms_utility.get_time;
begin
  while dbms_utility.get_time - t0 < p_secs * 100 loop
    execute immediate 'select sum(amount) from cmp_orders where customer_id = ' || (mod(n, 5000) + 1)
                      || ' and order_id > -' || (p_tag * 10000000 + n) into v;
    n := n + 1;
  end loop;
  dbms_output.put_line('EXECS=' || n);
end;
/
select 'ROWS=' || count(*) from cmp_orders;
exit
