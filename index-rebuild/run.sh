#!/usr/bin/env bash
# Oracle index rebuild lab — driver. Everything runs INSIDE the container via `docker exec`, so you only need
# Docker. Companion to "Should You Still Rebuild Oracle Indexes? The Old Rules, Measured on 26ai."
#
#   SETUP  : put the database in ARCHIVELOG (like production, so redo numbers are real), then build two identical
#            1,000,000-row tables R1/R2 whose index on a scattered key grew by leaf splits, like an OLTP index.
#   RULES  : delete 50% of both tables. INDEX_STATS now says "rebuild" (50% deleted leaf rows). Rebuild R2's
#            index only: it shrinks to ~37% of the leaf blocks and its range scans and fast full scans get cheaper
#            in proportion, but the height doesn't change and a single-key lookup costs the same gets.
#   REGROW : insert 3 waves of 500,000 new rows into both. The un-rebuilt index reuses the deleted space (deleted
#            leaf rows -> 0 with no rebuild, almost no splits). The rebuilt one, packed 90% full, splits ~20x more
#            in the first wave; after that the two indexes trade places as each one's blocks fill and split
#            together. Lookups stay identical.
#   QUEUE  : the shape where an index really does need help: ids from a counter, oldest rows deleted except 1% of
#            stragglers, new rows on the right. Reading the 9,000 oldest rows costs ~1,700 gets. INDEX_STATS shows
#            ~the same % deleted as RULES -- same number, opposite verdict. COALESCE / SHRINK SPACE COMPACT /
#            REBUILD ONLINE each fix it; measured time, redo, segment size. REBUILD ... NOLOGGING generates almost
#            no redo and leaves the index marked NOLOGGING afterwards.
#   LOCKS  : with another session holding an uncommitted DELETE of a key in the sparse part of the index:
#            ANALYZE ... VALIDATE STRUCTURE fails at once (ORA-00054); the ONLINE variant works but leaves
#            INDEX_STATS empty; COALESCE and SHRINK SPACE COMPACT don't wait and still compact the index;
#            REBUILD ONLINE waits for the transaction to end, while new DML from other sessions carries on.
#
#   ./run.sh up       # start the database (first run pulls the image)
#   ./run.sh setup    # ARCHIVELOG + build R1/R2
#   ./run.sh rules    # drill 1
#   ./run.sh regrow   # drill 2 (after rules)
#   ./run.sh queue    # drill 3
#   ./run.sh locks    # drill 4
#   ./run.sh all      # setup -> rules -> regrow -> queue -> locks
#   ./run.sh sql      # SQL*Plus as SYSDBA
#   ./run.sh down / destroy
#
# Disk: ARCHIVELOG keeps every archived log inside the container (~1.5 GB per full run). ./run.sh destroy removes it.
set -euo pipefail
cd "$(dirname "$0")"

C=ora-index-rebuild-lab
STATE=.state
export LAB_PORT="${LAB_PORT:-1521}"

die() { echo "!! FAIL: $*" >&2; exit 1; }
run_sys() { docker exec -i "$C" sqlplus -s -L "/ as sysdba" "$@"; }
# kv "<output>" KEY -> value of KEY=value (values never contain spaces)
kv() { printf '%s\n' "$1" | tr ' ' '\n' | grep -E "^$2=" | head -1 | cut -d= -f2-; }
save() { echo "$1=$2" >> "$STATE"; }
load() { [ -f "$STATE" ] || die "no state -- run the earlier steps first"; . "./$STATE"; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }        # float a < b
r1() { awk -v a="$1" 'BEGIN { printf "%.1f", a }'; }                # round to 1 decimal

wait_healthy() {
  echo "Waiting for the database to be ready..."
  for i in $(seq 1 90); do
    if docker exec "$C" healthcheck.sh >/dev/null 2>&1; then echo "Database is ready."; return 0; fi
    sleep 5
  done
  die "timed out waiting for the database"
}

istat()  { run_sys @/dev/stdin "$1" < scripts/istat.sql; }
lookup() { run_sys @/dev/stdin "$1" < scripts/lookup.sql | tr '\n' ' '; }
rscan()  { run_sys @/dev/stdin "$1" < scripts/rscan.sql | tr '\n' ' '; }
grow()   { run_sys @/dev/stdin "$1" "$2" < scripts/grow.sql | tr '\n' ' '; }
qscan()  { run_sys @/dev/stdin "$1" < scripts/qscan.sql | tr '\n' ' '; }
fix()    { run_sys @/dev/stdin "$1" "$2" < scripts/fix.sql | tr '\n' ' '; }
show_istat() { printf '   %-6s %s\n' "$1" "$(echo "$2" | sed 's/HEIGHT=/height=/;s/LF_BLKS=/leaf_blocks=/;s/LF_ROWS=/leaf_rows=/;s/DEL_LF_ROWS=/deleted=/;s/DEL_PCT=/del%=/;s/PCT_USED=/pct_used=/')"; }

# timed "<statement or PL/SQL block>": runs it in FREEPDB1, timed inside the database; prints SECS=… (and ERR=ORA-…)
timed() {
  run_sys <<EOF
alter session set container = FREEPDB1;
set serveroutput on feedback off heading off
declare t0 number := dbms_utility.get_time;
begin
  begin
    execute immediate q'[$1]';
    dbms_output.put_line('SECS=' || to_char((dbms_utility.get_time - t0) / 100, 'FM990.00'));
  exception when others then
    dbms_output.put_line('ERR=' || regexp_substr(sqlerrm, 'ORA-[0-9]+') || ' SECS=' || to_char((dbms_utility.get_time - t0) / 100, 'FM990.00'));
  end;
end;
/
EOF
}

cmd_up() { docker compose up -d; wait_healthy; }

cmd_setup() {
  wait_healthy
  if [ "$(run_sys < scripts/logmode.sql | tr -d '[:space:]')" != "ARCHIVELOG" ]; then
    echo ">> ARCHIVELOG mode (a restart), so the redo numbers match a production database..."
    run_sys < scripts/archivelog.sql >/dev/null || die "archivelog.sql failed"
    [ "$(run_sys < scripts/logmode.sql | tr -d '[:space:]')" = "ARCHIVELOG" ] || die "database is not in ARCHIVELOG mode"
    wait_healthy
  fi
  echo ">> Building R1 and R2: 1,000,000 rows each, index on a scattered key, grown by leaf splits..."
  run_sys < scripts/setup.sql >/dev/null || die "setup.sql failed"
  local a b; a=$(istat R1_K); b=$(istat R2_K)
  show_istat R1_K "$a"; show_istat R2_K "$b"
  [ "$(kv "$a" LF_ROWS)" = 1000000 ] && [ "$(kv "$a" LF_BLKS)" = "$(kv "$b" LF_BLKS)" ] || die "R1/R2 indexes not identical"
  : > "$STATE"
  echo ">> Setup complete."
}

cmd_rules() {
  load
  echo ">> DELETE 50% of the rows (every even id) from R1 and R2, commit."
  run_sys < scripts/delete.sql >/dev/null || die "delete.sql failed"
  local a b la lb s1 s2
  a=$(istat R1_K); b=$(istat R2_K); show_istat R1_K "$a"; show_istat R2_K "$b"
  [ "$(kv "$a" DEL_PCT)" -ge 45 ] || die "expected ~50% deleted leaf rows, got $(kv "$a" DEL_PCT)%"
  echo "   -> the classic rule (deleted leaf rows > 20%) says: rebuild both."
  la=$(lookup R2); echo "   R2 key lookup BEFORE rebuild: $la"
  echo ">> ALTER INDEX ix.r2_k REBUILD  (R1 is left alone)"
  run_sys < scripts/rebuild_r2.sql >/dev/null || die "rebuild failed"
  b=$(istat R2_K); show_istat R2_K "$b"
  lb=$(lookup R2); echo "   R2 key lookup AFTER rebuild:  $lb"
  [ "$(kv "$b" HEIGHT)" = "$(kv "$a" HEIGHT)" ] || die "expected the rebuild to leave the height unchanged"
  [ "$(r1 "$(kv "$la" GETS_PER_LOOKUP)")" = "$(r1 "$(kv "$lb" GETS_PER_LOOKUP)")" ] || die "expected identical gets per lookup before/after rebuild"
  [ $(( $(kv "$b" LF_BLKS) * 100 )) -le $(( $(kv "$a" LF_BLKS) * 50 )) ] || die "expected the rebuild to shrink the leaf blocks"
  echo "   -> leaf blocks $(kv "$a" LF_BLKS) -> $(kv "$b" LF_BLKS), height $(kv "$a" HEIGHT) -> $(kv "$b" HEIGHT), gets per lookup $(kv "$la" GETS_PER_LOOKUP) -> $(kv "$lb" GETS_PER_LOOKUP)."
  echo ">> Index-only scans of the same 500,000 keys: R1 (deleted in place) vs R2 (rebuilt)"
  s1=$(rscan R1); s2=$(rscan R2)
  echo "   R1: $s1"; echo "   R2: $s2"
  [ "$(kv "$s1" RANGE_ROWS)" = "$(kv "$s2" RANGE_ROWS)" ] || die "expected the same rows from both range scans"
  [ $(( $(kv "$s2" RANGE_GETS) * 100 )) -le $(( $(kv "$s1" RANGE_GETS) * 50 )) ] || die "expected the rebuilt index's range scan to cost <=50% of R1's"
  [ $(( $(kv "$s2" FFS_GETS) * 100 )) -le $(( $(kv "$s1" FFS_GETS) * 50 )) ] || die "expected the rebuilt index's fast full scan to cost <=50% of R1's"
  echo "   -> the rebuild made scans that read many leaf blocks cheaper (range $(kv "$s1" RANGE_GETS) -> $(kv "$s2" RANGE_GETS), fast full $(kv "$s1" FFS_GETS) -> $(kv "$s2" FFS_GETS)); single-key lookups didn't change."
}

cmd_regrow() {
  load
  local w off g1 g2 a b t1=0 t2=0 rd1=0 rd2=0
  for w in 1 2 3; do
    off=$(( 1000000 + (w - 1) * 500000 ))
    echo ">> Wave $w: insert 500,000 new rows into both tables"
    g1=$(grow R1 $off); a=$(istat R1_K)
    g2=$(grow R2 $off); b=$(istat R2_K)
    printf '   R1 (never rebuilt): leaf splits=%-5s redo=%-6s MB  leaf_blocks=%-5s deleted=%s\n' "$(kv "$g1" LEAF_SPLITS)" "$(kv "$g1" REDO_MB)" "$(kv "$a" LF_BLKS)" "$(kv "$a" DEL_LF_ROWS)"
    printf '   R2 (rebuilt)      : leaf splits=%-5s redo=%-6s MB  leaf_blocks=%-5s deleted=%s\n' "$(kv "$g2" LEAF_SPLITS)" "$(kv "$g2" REDO_MB)" "$(kv "$b" LF_BLKS)" "$(kv "$b" DEL_LF_ROWS)"
    t1=$(( t1 + $(kv "$g1" LEAF_SPLITS) )); t2=$(( t2 + $(kv "$g2" LEAF_SPLITS) ))
    rd1=$(awk -v a="$rd1" -v b="$(kv "$g1" REDO_MB)" 'BEGIN { print a + b }')
    rd2=$(awk -v a="$rd2" -v b="$(kv "$g2" REDO_MB)" 'BEGIN { print a + b }')
    if [ "$w" = 1 ]; then
      [ "$(kv "$a" DEL_LF_ROWS)" = 0 ] || die "expected R1's deleted leaf rows to be reused (0), got $(kv "$a" DEL_LF_ROWS)"
      [ "$(kv "$g2" LEAF_SPLITS)" -ge $(( $(kv "$g1" LEAF_SPLITS) * 10 )) ] || die "expected the rebuilt index to split >=10x more in wave 1"
      echo "   -> R1 reused its deleted space (deleted 500,000 -> 0) without a rebuild; the rebuilt R2 paid $(kv "$g2" LEAF_SPLITS) leaf splits vs $(kv "$g1" LEAF_SPLITS)."
    fi
    if [ "$w" = 2 ]; then
      [ $(( $(kv "$b" LF_BLKS) * 100 )) -ge $(( $(kv "$a" LF_BLKS) * 95 )) ] || die "expected the rebuilt index to be no smaller than R1 after wave 2"
      echo "   -> the rebuilt index's blocks filled and split together: now it is the bigger one."
    fi
    if [ "$w" = 3 ]; then
      echo "   -> and now R1's turn to split: the two indexes trade places from wave to wave."
    fi
  done
  echo "   totals over 1,500,000 inserts: leaf splits R1=$t1 R2=$t2, redo R1=${rd1} MB R2=${rd2} MB"
  a=$(lookup R1); b=$(lookup R2)
  echo "   key lookups now: R1 $a | R2 $b"
  [ "$(r1 "$(kv "$a" GETS_PER_LOOKUP)")" = "$(r1 "$(kv "$b" GETS_PER_LOOKUP)")" ] || die "expected identical lookup cost"
  [ "$t2" -gt "$t1" ] || die "expected the rebuilt index to need more leaf splits in total"
}

cmd_queue() {
  echo ">> Building Q1..Q3: counter ids, oldest 900,000 deleted except 1-in-100 stragglers, 900,000 new rows on the right..."
  run_sys < scripts/queue.sql >/dev/null || die "queue.sql failed"
  local s q f r
  s=$(istat Q1_PK); show_istat Q1_PK "$s"
  q=$(qscan Q1); echo "   oldest-rows scan: $q"
  [ "$(kv "$q" ROWS)" = 9000 ] || die "expected 9,000 straggler rows"
  [ "$(kv "$q" GETS)" -ge 1000 ] || die "expected the sparse left side to cost >=1,000 gets, got $(kv "$q" GETS)"
  echo "   -> $(kv "$s" DEL_PCT)% deleted leaf rows -- about the same number as R1/R2 in drill 1, where no rebuild was needed."
  local i=1 op
  for op in "coalesce" "shrink space compact" "rebuild online"; do
    f=$(fix Q$i "$op"); r=$(qscan Q$i)
    printf '   %-22s %-28s scan after: %-22s segment blocks=%s\n' "$op" "$f" "$r" "$(run_sys @/dev/stdin Q${i}_PK < scripts/segblocks.sql | tr -d '[:space:]')"
    [ $(( $(kv "$r" GETS) * 100 )) -le $(( $(kv "$q" GETS) * 5 )) ] || die "expected $op to cut the scan to <=5% of the gets"
    i=$((i + 1))
  done
  echo ">> ALTER INDEX ix.q3_pk REBUILD ONLINE NOLOGGING"
  f=$(fix Q3 "rebuild online nologging"); echo "   $f"
  local lg; lg=$(run_sys < scripts/q3logging.sql | tr -d '[:space:]')
  echo "   dba_indexes.logging for Q3_PK afterwards: $lg"
  [ "$lg" = NO ] || die "expected the index to stay NOLOGGING after the rebuild"
  echo "   -> almost no redo, and the index stays NOLOGGING for every later direct-path operation until you change it back."
  run_sys < scripts/q3relog.sql >/dev/null
}

# hold <table> <seconds>: a background session deletes a straggler key in the sparse left part of the index
# (id 450000) and keeps the transaction open, then rolls back.
hold() {
  run_sys >/dev/null <<EOF &
alter session set container = FREEPDB1;
delete from ix.$1 where id = 450000;
exec dbms_session.sleep($2)
rollback;
EOF
  sleep 3
}

cmd_locks() {
  local out e op tq tqu i
  echo ">> Rebuilding the sparse queue tables, so every operation below has real work to do..."
  run_sys < scripts/queue.sql >/dev/null || die "queue.sql failed"
  echo ">> Another session holds an uncommitted DELETE of a key in the sparse part of the index for each test."
  hold Q1 12
  out=$(timed "analyze index ix.q1_pk validate structure")
  echo "   ANALYZE ... VALIDATE STRUCTURE         -> $(kv "$out" ERR) after $(kv "$out" SECS)s"
  [ "$(kv "$out" ERR)" = ORA-00054 ] || die "expected ORA-00054 from VALIDATE STRUCTURE, got: $out"
  wait
  hold Q1 12
  out=$(run_sys <<'EOF'
alter session set container = FREEPDB1;
set heading off feedback off
analyze index ix.q1_pk validate structure online;
select 'STATS_ROWS=' || count(*) from index_stats;
EOF
)
  echo "   ... VALIDATE STRUCTURE ONLINE          -> works, INDEX_STATS rows: $(kv "$out" STATS_ROWS)"
  [ "$(kv "$out" STATS_ROWS)" = 0 ] || die "expected INDEX_STATS to stay empty after ONLINE"
  wait
  for op in "coalesce" "shrink space compact"; do
    if [ "$op" = coalesce ]; then tq=q1; tqu=Q1; else tq=q3; tqu=Q3; fi
    hold "$tqu" 12
    out=$(timed "alter index ix.${tq}_pk $op")
    e=$(kv "$out" SECS)
    [ -z "$(kv "$out" ERR)" ] || die "$op failed: $out"
    wait
    i=$(qscan "$tqu")
    echo "   ALTER INDEX ... $(printf '%-22s' "$op") -> done in ${e}s (didn't wait); oldest-rows scan now $(kv "$i" GETS) gets"
    lt "$e" 9 || die "expected $op not to wait for the 12 s open transaction"
    [ "$(kv "$i" GETS)" -le 100 ] || die "expected $op to have compacted the sparse index"
  done
  hold Q2 15
  ( timed "alter index ix.q2_pk rebuild online" > .rebuild_out ) &
  local rb=$!
  sleep 3
  out=$(timed "begin update ix.q2 set status = 'DONE' where id = 960000; commit; end;")
  local dml; dml=$(kv "$out" SECS)
  wait "$rb"; wait
  local reb; reb=$(kv "$(cat .rebuild_out)" SECS); rm -f .rebuild_out
  echo "   ALTER INDEX ... rebuild online         -> waited for the open transaction: ${reb}s"
  echo "   meanwhile, new DML on another row        -> ${dml}s (not blocked)"
  lt 8 "$reb" || die "expected REBUILD ONLINE to wait for the open transaction"
  lt "$dml" 5 || die "expected new DML not to be blocked behind the online rebuild"
}

cmd_all() {
  cmd_setup; echo
  cmd_rules; echo
  cmd_regrow; echo
  cmd_queue; echo
  cmd_locks; echo
  echo ">> PASS: 50% deleted -> the rebuild shrank the index and its scans, not its height or key lookups, and the"
  echo ">>       untouched index reused the space; the queue index needed help and COALESCE gave it without"
  echo ">>       waiting; VALIDATE STRUCTURE hit ORA-00054; REBUILD ONLINE waited for an open transaction."
  echo ">> ALL DRILLS COMPLETE"
}

cmd_sql()     { docker exec -it "$C" sqlplus "/ as sysdba"; }
cmd_down()    { docker compose down; }
cmd_destroy() { rm -f "$STATE" .rebuild_out; docker compose down -v; }

case "${1:-}" in
  up) cmd_up ;;
  setup) cmd_setup ;;
  rules) cmd_rules ;;
  regrow) cmd_regrow ;;
  queue) cmd_queue ;;
  locks) cmd_locks ;;
  all) cmd_all ;;
  sql) cmd_sql ;;
  down) cmd_down ;;
  destroy) cmd_destroy ;;
  *) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
