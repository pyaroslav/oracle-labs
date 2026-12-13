#!/usr/bin/env bash
# Oracle AWR compare-periods lab — driver. The same regression (an index the optimizer stops using) compared with the
# AWR Compare Periods report (DBMS_WORKLOAD_REPOSITORY.AWR_DIFF_REPORT_TEXT, what awrddrpt.sql runs) under different
# workload shapes, on Oracle AI Database 26ai Free. Everything runs via `docker exec`, so you only need Docker.
# Companion to the post on comparing two AWR reports.
#
#   POOL     : one worker that never stops (a busy pool thread), 30 s with the index, 30 s without. Asserted: DB time
#              is about the same in both periods and DB CPU is most of it; the statement ran at least 20x fewer times
#              and took at least 20x longer per execution; logical reads per second went DOWN; AWR holds two plans for
#              it. Report: pool-report.txt.
#   BATCH    : a fixed job (3,000 executions) in two equal windows. Asserted: the job 20x slower, DB time at least 3x.
#              Report: batch-report.txt.
#   LITERALS : the same query with literals, every text unique, 30 s good and 30 s bad. Asserted: AWR stored under 5%
#              of the statements it ran (TOPNSQL DEFAULT); ASH grouped by FORCE_MATCHING_SIGNATURE puts most samples
#              in one family of many SQL_IDs and shows the plan change; with TOPNSQL MAXIMUM most statements have left the
#              shared pool by snapshot time, and AWR stores no more than are left.
#              Report: literals-report.txt.
#   LENGTH   : the same good workload, 20 s against 60 s. Asserted: total DB time clearly higher, DB time per second about
#              the same. Report: length-report.txt.
#   BASELINE : a good period kept as a baseline survives DROP_SNAPSHOT_RANGE; a dropped period gives ORA-20020; the
#              baseline still compares against a new bad period.
#   RESTART  : a period with an instance restart in it gives ORA-20019. (Restarts the database; runs last in `all`.)
#
#   ./run.sh up         # start the container (first run pulls the image)
#   ./run.sh setup      # table, index, workload procedures (every drill runs it if needed)
#   ./run.sh pool | batch | literals | length | baseline | restart
#   ./run.sh all        # every drill, about eight minutes
#   ./run.sh sql        # SQL*Plus as SYSDBA (CDB root, where the AWR snapshots are)
#   ./run.sh down / destroy
set -euo pipefail
cd "$(dirname "$0")"

C=ora-awr-compare-lab
export LAB_PORT="${LAB_PORT:-1521}"
APPC="labuser/Lab_Passw0rd1@localhost:1521/FREEPDB1"
SQL_LIKE="SELECT SUM(AMOUNT) FROM CMP_ORDERS WHERE CUSTOMER_ID = MOD(%"

die() { echo "!! FAIL: $*" >&2; exit 1; }
ok()  { echo "   OK: $*"; }
sys() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "/ as sysdba" 2>&1 || true; }
app() { { cat; printf '\nexit\n'; } | docker exec -i "$C" sqlplus -s -L "$APPC" 2>&1 || true; }
# first non-empty line of a query, trimmed
sysv() { printf 'set heading off feedback off pages 0 lines 400 verify off\n%s\n' "$1" | sys | sed 's/^[ \t]*//;s/[ \t\r]*$//' | { grep -v '^$' || true; } | head -1; }
num() { { printf '%s' "$1" | grep -oE "$2=[0-9.]+" || true; } | head -1 | cut -d= -f2; }
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'; }
snap() { sysv "select dbms_workload_repository.create_snapshot() from dual;"; }
visible()   { echo "alter index cmp_orders_cust_ix $1;" | app >/dev/null; }
pool()      { num "$(printf 'set serveroutput on\nexec cmp_pool(%s)\n' "$1" | app)" EXECS; }
literals()  { num "$(printf 'set serveroutput on\nexec cmp_literals(%s, %s)\n' "$1" "$2" | app)" EXECS; }
batch()     { num "$(printf 'set serveroutput on\nexec cmp_batch(%s, %s)\n' "$1" "$2" | app)" BUSY_CS; }

# time-model / sysstat delta between two snapshots (instance level, CDB root rows)
tm() { sysv "select round((e.value - b.value) / 1e6, 2) from dba_hist_sys_time_model b join dba_hist_sys_time_model e
  on e.dbid = b.dbid and e.instance_number = b.instance_number and e.con_dbid = b.con_dbid and e.stat_id = b.stat_id
  where b.stat_name = '$1' and b.snap_id = $2 and e.snap_id = $3 and b.con_dbid = b.dbid and b.dbid = (select dbid from v\$database);"; }
st() { sysv "select e.value - b.value from dba_hist_sysstat b join dba_hist_sysstat e
  on e.dbid = b.dbid and e.instance_number = b.instance_number and e.con_dbid = b.con_dbid and e.stat_id = b.stat_id
  where b.stat_name = '$1' and b.snap_id = $2 and e.snap_id = $3 and b.con_dbid = b.dbid and b.dbid = (select dbid from v\$database);"; }
secs() { sysv "select round(extract(day from d) * 86400 + extract(hour from d) * 3600 + extract(minute from d) * 60 + extract(second from d), 1)
  from (select e.end_interval_time - b.end_interval_time d from dba_hist_snapshot b, dba_hist_snapshot e
        where b.snap_id = $1 and e.snap_id = $2 and b.dbid = e.dbid and b.dbid = (select dbid from v\$database));"; }
# executions / ms per execution of a SQL_ID between two snapshots
sqlx() { sysv "select 'EX=' || nvl(sum(executions_delta), 0) || ' MS=' || to_char(round(sum(elapsed_time_delta) / nullif(sum(executions_delta), 0) / 1000, 4), 'FM99990.0000')
  from dba_hist_sqlstat where sql_id = '$1' and snap_id > $2 and snap_id <= $3 and dbid = (select dbid from v\$database);"; }
# the workload statement's SQL_ID, from AWR (V$SQL may have aged it out)
hot_sqlid() { sysv "select nvl(max(sql_id), 'none') from dba_hist_sqltext where sql_text like '$SQL_LIKE' and dbid = (select dbid from v\$database);"; }

# the compare report for (b1,e1) against (b2,e2), into a file; returns the first ORA- code, if any
report() {
  printf 'set heading off feedback off pages 0 lines 400 long 1000000 trimspool on verify off
column dbid new_value d noprint
select dbid from v$database;
select output from table(dbms_workload_repository.awr_diff_report_text(&d, 1, %s, %s, &d, 1, %s, %s));\n' "$1" "$2" "$3" "$4" | sys > "$5"
  { grep -oE 'ORA-[0-9]{5}' "$5" || true; } | head -1
}
need_report() { local e; e=$(report "$@"); [ -z "$e" ] || die "compare report failed: $e"; grep -q 'COMPARE PERIOD REPORT' "$5" || die "no report in $5"; }

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for _ in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

cmd_setup() {
  local o
  o=$(docker exec -i "$C" sqlplus -s -L "$APPC" < scripts/setup.sql 2>&1 || true)
  [ "$(num "$o" ROWS)" = 400000 ] || die "setup: $o"
  echo "exec dbms_workload_repository.modify_snapshot_settings(topnsql => 'DEFAULT')" | sys >/dev/null
  # warm up both plans and the literal path, so neither period pays for cold caches or first parses
  visible invisible; pool 3 >/dev/null; visible visible; pool 3 >/dev/null; literals 3 9 >/dev/null
  ok "CMP_ORDERS: 400,000 rows, 5,000 customers, index on CUSTOMER_ID; procedures created; warmed up"
}
ensure_setup() {
  [ "$(printf 'set heading off feedback off\nselect count(*) from user_procedures where object_name like %s;\n' "'CMP_%'" | app | tr -d '[:space:]')" = 3 ] || cmd_setup
  visible visible
}

cmd_pool() {
  echo "== POOL: one worker that never stops; 30 s with the index, 30 s without it"
  ensure_setup
  local b1 e1 b2 e2 x1 x2 id d1 d2 c1 c2 s1 s2 r1 r2 p1 p2 m1 m2 plans
  b1=$(snap); x1=$(pool 30); e1=$(snap)
  visible invisible
  b2=$(snap); x2=$(pool 30); e2=$(snap)
  visible visible
  id=$(hot_sqlid); [ "$id" != none ] || die "the workload statement isn't in AWR"
  d1=$(tm 'DB time' "$b1" "$e1"); d2=$(tm 'DB time' "$b2" "$e2")
  c1=$(tm 'DB CPU' "$b1" "$e1");  c2=$(tm 'DB CPU' "$b2" "$e2")
  s1=$(secs "$b1" "$e1"); s2=$(secs "$b2" "$e2")
  r1=$(st 'session logical reads' "$b1" "$e1"); r2=$(st 'session logical reads' "$b2" "$e2")
  p1=$(sqlx "$id" "$b1" "$e1"); p2=$(sqlx "$id" "$b2" "$e2")
  m1=$(num "$p1" MS); m2=$(num "$p2" MS)
  plans=$(sysv "select count(distinct plan_hash_value) from dba_hist_sqlstat where sql_id = '$id' and snap_id > $b1 and snap_id <= $e2;")
  need_report "$b1" "$e1" "$b2" "$e2" pool-report.txt
  echo "   good: ${x1} executions, DB time ${d1} s (DB CPU ${c1} s) in ${s1} s, $(num "$p1" EX) in AWR at ${m1} ms each"
  echo "   bad : ${x2} executions, DB time ${d2} s (DB CPU ${c2} s) in ${s2} s, $(num "$p2" EX) in AWR at ${m2} ms each"
  awk -v a="$d1" -v b="$d2" 'BEGIN { r = b / a; exit !(r > 0.7 && r < 1.4) }' || die "DB time should be about the same: $d1 vs $d2"
  awk -v a="$c1" -v b="$d1" -v c="$c2" -v d="$d2" 'BEGIN { exit !(a / b >= 0.7 && c / d >= 0.7) }' || die "DB CPU should be most of DB time"
  ok "DB time about the same (${d1} s vs ${d2} s), DB CPU most of it in both: the headline numbers say nothing changed"
  ge "$x1" $(( x2 * 20 )) || die "executions should drop at least 20x: $x1 vs $x2"
  awk -v a="$m1" -v b="$m2" 'BEGIN { exit !(b >= a * 20 && b > 0) }' || die "ms per execution should rise at least 20x: $m1 vs $m2"
  ok "the statement ran $(( x1 / (x2 > 0 ? x2 : 1) ))x fewer times and took ${m2} ms per execution instead of ${m1}"
  awk -v a="$r1" -v s="$s1" -v b="$r2" -v t="$s2" 'BEGIN { exit !(b / t < a / s) }' || die "logical reads per second should fall: $r1/$s1 vs $r2/$s2"
  ok "logical reads per second went DOWN ($(awk -v a="$r1" -v s="$s1" 'BEGIN{printf "%d", a/s}') -> $(awk -v a="$r2" -v s="$s2" 'BEGIN{printf "%d", a/s}')): the regression looks like less work"
  [ "$plans" = 2 ] || die "AWR should hold two plans for $id, has $plans"
  grep -q "^$id" pool-report.txt || die "$id should be in the compare report's Top SQL"
  ok "AWR holds 2 plans for SQL_ID $id; it leads Top SQL Comparison in pool-report.txt"
}

cmd_batch() {
  echo "== BATCH: a fixed job of 3,000 executions, in two 45 s windows"
  ensure_setup
  local b1 e1 b2 e2 u1 u2 id d1 d2 p1 p2
  b1=$(snap); u1=$(batch 3000 45); e1=$(snap)
  visible invisible
  b2=$(snap); u2=$(batch 3000 45); e2=$(snap)
  visible visible
  id=$(hot_sqlid)
  d1=$(tm 'DB time' "$b1" "$e1"); d2=$(tm 'DB time' "$b2" "$e2")
  p1=$(sqlx "$id" "$b1" "$e1"); p2=$(sqlx "$id" "$b2" "$e2")
  need_report "$b1" "$e1" "$b2" "$e2" batch-report.txt
  echo "   good: job busy $(awk -v c="$u1" 'BEGIN{printf "%.2f", c/100}') s, DB time ${d1} s, statement in AWR: $(num "$p1" EX) executions"
  echo "   bad : job busy $(awk -v c="$u2" 'BEGIN{printf "%.2f", c/100}') s, DB time ${d2} s, statement in AWR: $(num "$p2" EX) executions"
  [ -n "$u1" ] && [ -n "$u2" ] || die "the job didn't report its busy time"
  awk -v a="$u1" -v b="$u2" 'BEGIN { exit !(b >= a * 20) }' || die "the job should take at least 20x longer: $u1 vs $u2 cs"
  awk -v a="$d1" -v b="$d2" 'BEGIN { exit !(b >= a * 3) }' || die "DB time should rise at least 3x: $d1 vs $d2"
  ok "the same 3,000-execution job, DB time ${d1} s -> ${d2} s: with fixed work, the regression shows up in DB time"
  [ "$(num "$p2" EX)" = 3000 ] || die "AWR should hold the statement in the bad window"
  [ "$(num "$p1" EX)" -lt 3000 ] && ok "in the good window the statement was too cheap to make AWR's top SQL: AWR stored $(num "$p1" EX) of its 3,000 executions" || true
}

cmd_literals() {
  echo "== LITERALS: the same query with literals (every text unique), 30 s good, 30 s bad"
  ensure_setup
  local pdb uid b1 e1 b2 e2 x1 x2 a1 a2 f1 f2 k1 k2 b3 e3 x3 k3
  pdb=$(sysv "select con_id from v\$pdbs where name = 'FREEPDB1';")
  uid=$(sysv "select user_id from cdb_users where username = 'LABUSER' and con_id = $pdb;")
  b1=$(snap); x1=$(literals 30 1); e1=$(snap)
  visible invisible
  b2=$(snap); x2=$(literals 30 2); e2=$(snap)
  # ASH (in memory, one sample a second): the workload's SELECT samples, grouped by FORCE_MATCHING_SIGNATURE
  ash() { sysv "with w as (select b.end_interval_time t0, e.end_interval_time t1 from dba_hist_snapshot b, dba_hist_snapshot e
      where b.snap_id = $1 and e.snap_id = $2 and b.dbid = e.dbid and b.dbid = (select dbid from v\$database)),
    a as (select h.force_matching_signature f, h.sql_id, h.sql_plan_hash_value p from v\$active_session_history h, w
      where h.sample_time > w.t0 and h.sample_time <= w.t1 and h.con_id = $pdb and h.user_id = $uid and h.sql_opname = 'SELECT'),
    top as (select f from a where f <> 0 group by f order by count(*) desc fetch first 1 row only),
    s as (select count(*) n, count(distinct sql_id) ids, max(f) fms from a where f = (select f from top)),
    pl as (select p from a where f = (select f from top) and p <> 0 group by p order by count(*) desc fetch first 1 row only),
    tot as (select count(*) n from a)
    select 'TOTAL=' || tot.n || ' TOP=' || s.n || ' IDS=' || s.ids || ' PLAN=' || pl.p || ' FMS=' || to_char(s.fms) from s, tot, pl;"; }
  a1=$(ash "$b1" "$e1"); a2=$(ash "$b2" "$e2")
  f1=$(num "$a1" FMS); f2=$(num "$a2" FMS)
  captured() { sysv "select count(distinct sql_id) from dba_hist_sqlstat where force_matching_signature = $1 and snap_id > $2 and snap_id <= $3 and dbid = (select dbid from v\$database);"; }
  k1=$(captured "$f1" "$b1" "$e1"); k2=$(captured "$f2" "$b2" "$e2")
  need_report "$b1" "$e1" "$b2" "$e2" literals-report.txt
  echo "   good: ${x1} executions, ${k1} of them stored in AWR; ASH ${a1}"
  echo "   bad : ${x2} executions, ${k2} of them stored in AWR; ASH ${a2}"
  [ "$f1" = "$f2" ] && [ -n "$f1" ] || die "both periods should share one force-matching signature: $f1 / $f2"
  awk -v k="$k1" -v x="$x1" -v l="$k2" -v y="$x2" 'BEGIN { exit !(k * 20 < x && l * 20 < y) }' || die "AWR should store under 5% of the statements"
  ok "AWR stored ${k1} of ${x1} and ${k2} of ${x2} statements (TOPNSQL DEFAULT): the regression has no SQL_ID to compare"
  for a in "$a1" "$a2"; do
    awk -v t="$(num "$a" TOTAL)" -v p="$(num "$a" TOP)" -v i="$(num "$a" IDS)" 'BEGIN { exit !(t > 0 && p / t >= 0.7 && i >= 10) }' || die "ASH: one signature should hold most samples across many SQL_IDs: $a"
  done
  [ "$(num "$a1" PLAN)" != "$(num "$a2" PLAN)" ] || die "ASH should show a different plan in the bad period: $a1 / $a2"
  ok "ASH by FORCE_MATCHING_SIGNATURE: one family, $(num "$a1" IDS) and $(num "$a2" IDS) different SQL_IDs, plan $(num "$a1" PLAN) -> $(num "$a2" PLAN)"
  echo "exec dbms_workload_repository.modify_snapshot_settings(topnsql => 'MAXIMUM')" | sys >/dev/null
  b3=$(snap); x3=$(literals 20 3)
  # how many of the family's cursors are still in the shared pool right before the snapshot
  local inpool; inpool=$(sysv "select count(*) from v\$sql where force_matching_signature = $f1 and con_id = $pdb;")
  e3=$(snap)
  echo "exec dbms_workload_repository.modify_snapshot_settings(topnsql => 'DEFAULT')" | sys >/dev/null
  visible visible
  k3=$(captured "$f1" "$b3" "$e3")
  awk -v p="$inpool" -v x="$x3" 'BEGIN { exit !(p < x * 0.9) }' || die "most statements should have left the shared pool: $inpool of $x3 still there"
  awk -v k="$k3" -v p="$inpool" 'BEGIN { exit !(k <= p) }' || die "AWR stored more than the shared pool held: $k3 > $inpool"
  ok "TOPNSQL MAXIMUM: ${inpool} of ${x3} statements were still in V\$SQL at snapshot time, AWR stored ${k3}: never more than the shared pool held"
}

cmd_length() {
  echo "== LENGTH: the same good workload, 20 s against 60 s"
  ensure_setup
  local b1 e1 b2 e2 d1 d2 s1 s2
  b1=$(snap); pool 20 >/dev/null; e1=$(snap)
  b2=$(snap); pool 60 >/dev/null; e2=$(snap)
  d1=$(tm 'DB time' "$b1" "$e1"); d2=$(tm 'DB time' "$b2" "$e2")
  s1=$(secs "$b1" "$e1"); s2=$(secs "$b2" "$e2")
  need_report "$b1" "$e1" "$b2" "$e2" length-report.txt
  echo "   20 s period: DB time ${d1} s in ${s1} s; 60 s period: DB time ${d2} s in ${s2} s"
  awk -v a="$d1" -v b="$d2" 'BEGIN { exit !(b / a > 1.8) }' || die "total DB time should be clearly higher in the 60 s period"
  awk -v a="$d1" -v s="$s1" -v b="$d2" -v t="$s2" 'BEGIN { r = (b / t) / (a / s); exit !(r > 0.7 && r < 1.4) }' || die "DB time per second should be about the same"
  ok "total DB time $(awk -v a="$d1" -v b="$d2" 'BEGIN{printf "%.1f", b/a}')x, DB time per second the same: compare rates, or periods of the same length"
}

cmd_baseline() {
  echo "== BASELINE: keep the good period; drop the rest of the snapshots; compare again"
  ensure_setup
  local g1 g2 b1 b2 n1 n2 kept e id
  echo "begin dbms_workload_repository.drop_baseline('CMP_GOOD'); exception when others then null; end;
/" | sys >/dev/null
  g1=$(snap); pool 20 >/dev/null; g2=$(snap)
  visible invisible
  b1=$(snap); pool 20 >/dev/null; b2=$(snap)
  echo "exec dbms_workload_repository.create_baseline($g1, $g2, 'CMP_GOOD')" | sys >/dev/null
  echo "exec dbms_workload_repository.drop_snapshot_range(1, $b2)" | sys >/dev/null
  kept=$(sysv "select listagg(snap_id, ',') within group (order by snap_id) from dba_hist_snapshot where snap_id <= $b2 and dbid = (select dbid from v\$database);")
  [ "$kept" = "$g1,$g2" ] || die "only the baseline's snapshots should be left, got: $kept"
  ok "DROP_SNAPSHOT_RANGE(1, $b2) left only snapshots $kept, the ones in baseline CMP_GOOD"
  e=$(report "$g1" "$g2" "$b1" "$b2" dropped-report.txt)
  [ "$e" = ORA-20020 ] || die "comparing against dropped snapshots should give ORA-20020, got: ${e:-no error}"
  ok "comparing against the dropped bad period: ORA-20020 (Database/Instance/Snapshot mismatch)"
  n1=$(snap); pool 20 >/dev/null; n2=$(snap)
  visible visible
  need_report "$g1" "$g2" "$n1" "$n2" baseline-report.txt
  id=$(hot_sqlid)
  grep -q "^$id" baseline-report.txt || die "the baseline comparison should show $id"
  ok "the baseline compares against a new bad period (baseline-report.txt)"
}

cmd_restart() {
  echo "== RESTART: a period with an instance restart in it"
  ensure_setup
  local s0 s1 s2 e
  s0=$(snap); pool 5 >/dev/null; s1=$(snap)
  printf 'shutdown immediate\nstartup\nalter pluggable database all open;\n' | sys >/dev/null
  wait_healthy >/dev/null
  s2=$(snap)
  e=$(report "$s0" "$s1" "$s1" "$s2" restart-report.txt)
  [ "$e" = ORA-20019 ] || die "a period with a restart should give ORA-20019, got: ${e:-no error}"
  ok "a period with a restart in it: ORA-20019 ($(grep -m1 -oE 'ORA-20019: .*' restart-report.txt | cut -c12-90))"
}

cmd_all() {
  local t=$SECONDS
  cmd_setup; cmd_pool; cmd_batch; cmd_literals; cmd_length; cmd_baseline; cmd_restart
  echo "== ALL DRILLS PASSED ($(( SECONDS - t )) s, $(sysv "select version_full from v\$instance;"))"
}

case "${1:-}" in
  up) docker compose up -d; wait_healthy ;;
  setup|pool|batch|literals|length|baseline|restart) wait_healthy >/dev/null; "cmd_$1" ;;
  all) wait_healthy; cmd_all ;;
  sql) docker exec -it "$C" sqlplus -L "/ as sysdba" ;;
  down) docker compose down ;;
  destroy) docker compose down -v ;;
  *) sed -n '2,30p' "$0"; exit 1 ;;
esac
