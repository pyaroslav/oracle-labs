-- A report that reads T without ORDER BY (an ORDER BY would sort everything into temp at the first fetch and need no
-- undo later): fetch one row, wait &1 seconds, read the rest.
set serveroutput on feedback off verify off
declare
  cursor c is select id, pad from t;
  r c%rowtype; n pls_integer := 0;
begin
  open c; fetch c into r;
  dbms_session.sleep(&1);
  loop fetch c into r; exit when c%notfound; n := n + 1; end loop;
  close c;
  dbms_output.put_line('QUERY=OK ' || n);
exception when others then dbms_output.put_line('QUERY=' || sqlerrm);
end;
/
exit
