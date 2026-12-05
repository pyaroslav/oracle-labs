-- run as APP: a fresh ORDERS / ORDER_LINES schema, two duality views and one order document
set feedback off serveroutput on
begin
  for v in (select view_name from user_views where view_name in ('ORDERS_DV','ORDERS_NODEL_DV')) loop
    execute immediate 'drop view ' || v.view_name;
  end loop;
  for t in (select table_name from user_tables where table_name in ('ORDER_LINES','ORDERS','APP_COPY')) loop
    execute immediate 'drop table ' || t.table_name || ' cascade constraints purge';
  end loop;
end;
/
create table orders (
  order_id      number primary key,
  customer      varchar2(30),
  status        varchar2(10),
  internal_note varchar2(30) default 'none');
create table order_lines (
  line_id  number primary key,
  order_id number not null references orders,
  sku      varchar2(20),
  qty      number);
create index order_lines_order_ix on order_lines (order_id);

-- the view the apps use: lines can be inserted, updated and deleted through the document
create or replace json relational duality view orders_dv as
  orders @insert @update @delete
  { _id : order_id, customer : customer, status : status,
    lines : order_lines @insert @update @delete
      [ { lineId : line_id, sku : sku, qty : qty } ] };

-- the same document, but lines can't be deleted through it
create or replace json relational duality view orders_nodel_dv as
  orders @insert @update @delete
  { _id : order_id, customer : customer, status : status,
    lines : order_lines @insert @update
      [ { lineId : line_id, sku : sku, qty : qty } ] };

insert into orders_dv values ('{"_id":1,"customer":"acme","status":"open","lines":[
  {"lineId":11,"sku":"bolt","qty":10},{"lineId":12,"sku":"nut","qty":20},{"lineId":13,"sku":"washer","qty":30}]}');
commit;

declare n number; l number; begin
  select count(*) into n from orders_dv;
  select count(*) into l from order_lines;
  dbms_output.put_line('DOCS=' || n || ' LINES=' || l);
end;
/
exit
