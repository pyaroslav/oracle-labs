-- A batch job that commits every 10,000 rows: rewrites all 200,000 rows 3 times (60 commits, about 5 MB of undo each).
set serveroutput on feedback off verify off
declare n pls_integer := 0;
begin
  for pass in 1..3 loop
    for b in 0..19 loop
      update t set pad = rpad(chr(97 + pass), 200, chr(97 + pass)) where id between b * 10000 + 1 and (b + 1) * 10000;
      commit; n := n + 1;
    end loop;
  end loop;
  dbms_output.put_line('WRITER=OK ' || n);
exception when others then dbms_output.put_line('WRITER=' || sqlerrm || '~after~' || n || '~commits');
end;
/
exit
