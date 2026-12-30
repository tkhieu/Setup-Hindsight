#!/bin/sh
# check_lock_capacity must account for live concurrent usage, not just the
# dump's own object count: on the real incident, the live catalog counted
# 33 tables + 2 sequences + 2969 non-constraint indexes + 61 constraints =
# 3065 objects. At the failing config (max_locks_per_transaction=64,
# max_connections=100, max_prepared_transactions=0) the OLD dump-only
# model's budget was 6400/2=3200, so 3065 would have PASSED -- yet the
# real restore at exactly that config failed with "out of shared memory".
# The term missing from that old model is live app concurrency: one live
# session was separately observed holding ~2900 locks (Postgres's planner
# takes an AccessShareLock on every index of a table it plans a query
# against) -- here, on the dump's busiest table (memory_units-shaped,
# ~2902 indexes). That is the most likely explanation for the gap, not a
# confirmed one: how many concurrent sessions were actually touching
# memory_units at the moment of the real failure was never recorded (see
# check_lock_capacity's own comment in bin/restore-db.sh). This fixture reproduces that
# exact shape (33 tables, 2 sequences, 2969 indexes with 2902 of them on
# ONE table, 61 constraints = 3065 total) and asserts the model now
# refuses at the failing config and accepts at the fixed one, plus the
# boundary either side of its own threshold with simpler numbers.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

LIVE_DB=hindsight_db

make_sandbox() {  # make_sandbox <dir> <mlpt> <maxconn> <maxprep>
  dir="$1" mlpt="$2" maxconn="$3" maxprep="$4"
  mkdir -p "$dir/bin/lib"
  cp "$SS/bin/restore-db.sh" "$dir/bin/restore-db.sh"
  cp "$SS/bin/lib/env.sh" "$dir/bin/lib/env.sh"
  cp "$SS/bin/lib/dump.sh" "$dir/bin/lib/dump.sh"
  cp "$SS/bin/lib/lock.sh" "$dir/bin/lib/lock.sh"
  cp "$SS/bin/lib/lock_capacity.sh" "$dir/bin/lib/lock_capacity.sh"
  chmod +x "$dir/bin/restore-db.sh"

  cat > "$dir/bin/hs" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$dir/hs.log"
case "\$1" in
  exec)
    shift
    case "\$*" in
      *"show max_locks_per_transaction"*) echo $mlpt ;;
      *"show max_connections"*) echo $maxconn ;;
      *"show max_prepared_transactions"*) echo $maxprep ;;
      *"SELECT count"*) echo 1 ;;
    esac
    has_stdin=0
    prev=""
    for a in "\$@"; do
      if [ "\$prev" = "-f" ] && [ "\$a" = "-" ]; then has_stdin=1; fi
      prev="\$a"
    done
    [ "\$has_stdin" = 1 ] && cat >/dev/null
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$dir/bin/hs"

  cat > "$dir/base.env" <<EOF
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=$LIVE_DB
EOF
  : > "$dir/secrets.env"
}

# make_dump_header/footer -- a dump shaped enough to pass the structural
# check, written incrementally so the 3065-object fixture below doesn't
# need to hold the whole thing in memory as one shell variable.
dump_header() {
  echo "--"
  echo "-- PostgreSQL database dump"
  echo "--"
  echo
  printf '%s\n' '\restrict FAKEKEY00000000000000000000000000000000000000000000000000000'
  echo
  echo "SET statement_timeout = 0;"
  echo "SET client_encoding = 'UTF8';"
}
dump_footer() {
  echo "--"
  echo "-- PostgreSQL database dump complete"
  echo "--"
  echo
  printf '%s\n' '\unrestrict FAKEKEY00000000000000000000000000000000000000000000000000000'
}

# make_incident_dump <dir> -- 33 tables, 2 sequences, 2969 non-constraint
# indexes (2902 of them on ONE table, memory_units -- the rest spread
# thinly over 32 other tables), 61 constraints. Total 3065, matching the
# real incident's own counted breakdown exactly.
make_incident_dump() {
  dir="$1"
  {
    dump_header
    echo "CREATE TABLE memory_units (id bigint);"
    i=0
    while [ "$i" -lt 2902 ]; do
      i=$((i + 1))
      echo "CREATE INDEX ix_mu_$i ON memory_units USING hnsw (embedding vector_cosine_ops) WHERE bank_id = $i;"
    done
    t=0
    while [ "$t" -lt 32 ]; do
      t=$((t + 1))
      echo "CREATE TABLE other_$t (id bigint);"
      # 67 extra indexes spread over the 32 other tables: 3 tables get 3,
      # the other 29 get 2 (3x3 + 29x2 = 9 + 58 = 67) -- every one of them
      # stays far below memory_units's 2902, so it never contends for
      # "busiest table".
      if [ "$t" -le 3 ]; then per_table=3; else per_table=2; fi
      k=0
      while [ "$k" -lt "$per_table" ]; do
        k=$((k + 1))
        echo "CREATE INDEX ix_other_${t}_${k} ON other_$t USING btree (id);"
      done
    done
    echo "CREATE SEQUENCE seq_1;"
    echo "CREATE SEQUENCE seq_2;"
    c=0
    while [ "$c" -lt 61 ]; do
      c=$((c + 1))
      echo "ALTER TABLE ONLY other_$(( (c % 32) + 1 ))"
      echo "    ADD CONSTRAINT con_$c UNIQUE (id);"
    done
    dump_footer
  } > "$dir/fixture-dump.sql"
  gzip -c "$dir/fixture-dump.sql" > "$dir/fixture-dump.sql.gz"
}

run_drill() {  # run_drill <dir> -- prints combined output, returns restore-db.sh's exit status
  dir="$1"
  ( cd "$dir" && ./bin/restore-db.sh --drill "$dir/fixture-dump.sql.gz" </dev/null 2>&1 )
}

# ============================================================================
# 1. Exact real-incident inputs: 3065 objects (33 tables + 2 sequences +
#    2969 indexes, 2902 of them on one table + 61 constraints) at the
#    FAILING config (64, 100, 0) must now be REFUSED.
# ============================================================================
T1="$(mktemp -d)"
trap 'rm -rf "$T1"' EXIT
make_sandbox "$T1" 64 100 0
make_incident_dump "$T1"
needed_count="$(gunzip -c "$T1/fixture-dump.sql.gz" | grep -c -E '^CREATE (TABLE|SEQUENCE|(UNIQUE )?INDEX)\b|^    ADD CONSTRAINT\b')"
[ "$needed_count" -eq 3065 ] || { echo "FAIL: test fixture is broken -- counted $needed_count objects, expected exactly 3065"; exit 1; }

if out="$(run_drill "$T1")"; then
  echo "FAIL: expected the real incident's exact inputs (3065 objects, 64, 100, 0) to be refused"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "max_locks_per_transaction" || { echo "FAIL: refusal message does not name max_locks_per_transaction:"; echo "$out"; exit 1; }
rm -rf "$T1"
trap - EXIT

# ============================================================================
# 2. The SAME 3065-object dump at the FIXED config (1024, 100, 0) must be
#    ACCEPTED.
# ============================================================================
T2="$(mktemp -d)"
trap 'rm -rf "$T2"' EXIT
make_sandbox "$T2" 1024 100 0
make_incident_dump "$T2"

if ! out="$(run_drill "$T2")"; then
  echo "FAIL: expected the real incident's exact inputs (3065 objects, 1024, 100, 0) to be accepted"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -q "Drill OK" || { echo "FAIL: missing 'Drill OK':"; echo "$out"; exit 1; }
rm -rf "$T2"
trap - EXIT

# ============================================================================
# 3. Boundary either side of the threshold, with simple controlled numbers
#    (mlpt=10, maxconn=20, maxprep=0 -> capacity=200, threshold=100).
#    One table T with N indexes (busiest_table_count=N) plus M standalone
#    sequences elsewhere (don't affect busiest_table_count): needed =
#    N+1+M, required = needed + N = 2N+1+M.
#    N=40, M=19 -> needed=60, required=100 (AT the threshold -- must PASS,
#      since the check is strictly "> threshold").
#    N=40, M=20 -> needed=61, required=101 (just OVER -- must REFUSE).
# ============================================================================
make_boundary_dump() {  # make_boundary_dump <dir> <N> <M>
  dir="$1" n="$2" m="$3"
  {
    dump_header
    echo "CREATE TABLE t (id bigint);"
    i=0
    while [ "$i" -lt "$n" ]; do
      i=$((i + 1))
      echo "CREATE INDEX ix_$i ON t USING btree (id);"
    done
    j=0
    while [ "$j" -lt "$m" ]; do
      j=$((j + 1))
      echo "CREATE SEQUENCE seq_$j;"
    done
    dump_footer
  } > "$dir/fixture-dump.sql"
  gzip -c "$dir/fixture-dump.sql" > "$dir/fixture-dump.sql.gz"
}

T3="$(mktemp -d)"
trap 'rm -rf "$T3"' EXIT
make_sandbox "$T3" 10 20 0
make_boundary_dump "$T3" 40 19
if ! out="$(run_drill "$T3")"; then
  echo "FAIL: expected required=100 (exactly at the threshold) to PASS"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -q "Drill OK" || { echo "FAIL: missing 'Drill OK' at the boundary-pass case:"; echo "$out"; exit 1; }
rm -rf "$T3"
trap - EXIT

T4="$(mktemp -d)"
trap 'rm -rf "$T4"' EXIT
make_sandbox "$T4" 10 20 0
make_boundary_dump "$T4" 40 20
if out="$(run_drill "$T4")"; then
  echo "FAIL: expected required=101 (just over the threshold) to be REFUSED"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "max_locks_per_transaction" || { echo "FAIL: refusal message does not name max_locks_per_transaction at the boundary-refuse case:"; echo "$out"; exit 1; }
rm -rf "$T4"
trap - EXIT

echo "ok"
