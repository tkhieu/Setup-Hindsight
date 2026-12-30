#!/bin/sh
# restore-db.sh must refuse a dump that is plainly too big for the
# db container's CURRENTLY CONFIGURED lock-table capacity, before any
# trial import (not deep inside it, and not only on the real-restore
# path) -- for both --drill and the real restore. A dump comfortably
# under that capacity must still pass through untouched (every OTHER
# existing restore test already proves this with a tiny fixture dump
# that creates nothing; this test additionally proves it for a dump
# that creates SOME objects, just not too many).
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

LIVE_DB=hindsight_db

make_sandbox() {  # make_sandbox <dir>
  dir="$1"
  mkdir -p "$dir/bin/lib"
  cp "$SS/bin/restore-db.sh" "$dir/bin/restore-db.sh"
  cp "$SS/bin/lib/env.sh" "$dir/bin/lib/env.sh"
  cp "$SS/bin/lib/dump.sh" "$dir/bin/lib/dump.sh"
  cp "$SS/bin/lib/lock.sh" "$dir/bin/lib/lock.sh"
  cp "$SS/bin/lib/lock_capacity.sh" "$dir/bin/lib/lock_capacity.sh"
  chmod +x "$dir/bin/restore-db.sh"

  # Fake hs answers the three `show ...` GUC queries this check makes
  # with a deliberately small, easy-to-reason-about capacity: 10 x
  # (20 + 0) = 200 nominal slots, 100 after the check's own 2x margin.
  cat > "$dir/bin/hs" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$dir/hs.log"
case "\$1" in
  stop|start)
    echo "fake-hs: VIOLATION: '\$1' called despite the lock-capacity refusal" >&2
    exit 9 ;;
  up|ps|url)
    exit 0 ;;
  exec)
    shift
    case "\$*" in
      *"DROP DATABASE"*)
        echo "fake-hs: VIOLATION: reached '\$*'" >&2
        exit 9 ;;
      *pg_isready*) exit 0 ;;
      *"show max_locks_per_transaction"*) echo 10 ;;
      *"show max_connections"*) echo 20 ;;
      *"show max_prepared_transactions"*) echo 0 ;;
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
  *)
    exit 0 ;;
esac
EOF
  chmod +x "$dir/bin/hs"
  : > "$dir/hs.log"

  cat > "$dir/base.env" <<EOF
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=$LIVE_DB
EOF
  : > "$dir/secrets.env"
}

# make_dump <dir> <n-indexes> -- a dump shaped enough to pass
# bin/lib/dump.sh's structural check, plus <n> top-level CREATE INDEX
# lines (the exact shape check_lock_capacity counts).
make_dump() {
  dir="$1" n="$2"
  {
    echo "--"
    echo "-- PostgreSQL database dump"
    echo "--"
    echo
    printf '%s\n' '\restrict FAKEKEY00000000000000000000000000000000000000000000000000000'
    echo
    echo "SET statement_timeout = 0;"
    echo "SET client_encoding = 'UTF8';"
    i=0
    while [ "$i" -lt "$n" ]; do
      i=$((i + 1))
      echo "CREATE INDEX ix_$i ON memory_units USING hnsw (embedding vector_cosine_ops) WHERE bank_id = $i;"
    done
    echo "--"
    echo "-- PostgreSQL database dump complete"
    echo "--"
    echo
    printf '%s\n' '\unrestrict FAKEKEY00000000000000000000000000000000000000000000000000000'
  } > "$dir/fixture-dump.sql"
  gzip -c "$dir/fixture-dump.sql" > "$dir/fixture-dump.sql.gz"
}

# ============================================================================
# 1. --drill with 150 indexes (> the 100-slot budget) must refuse BEFORE
#    the trial import, naming the setting -- and never call createdb.
# ============================================================================
T1="$(mktemp -d)"
trap 'rm -rf "$T1"' EXIT
make_sandbox "$T1"
make_dump "$T1" 150

cd "$T1"
if out="$(./bin/restore-db.sh --drill "$T1/fixture-dump.sql.gz" </dev/null 2>&1)"; then
  echo "FAIL: expected --drill to refuse an oversized dump (150 indexes against a 100-slot budget)"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "max_locks_per_transaction" \
  || { echo "FAIL: refusal message does not name max_locks_per_transaction:"; echo "$out"; exit 1; }
printf '%s\n' "$out" | grep -q "150" \
  || { echo "FAIL: refusal message does not state the dump's own object count:"; echo "$out"; exit 1; }
grep -q createdb "$T1/hs.log" && { echo "FAIL: createdb was called despite the refusal -- trial import must never start:"; cat "$T1/hs.log"; exit 1; }
cd - >/dev/null
rm -rf "$T1"
trap - EXIT

# ============================================================================
# 2. The real-restore path refuses the SAME oversized dump the same way,
#    before stopping hindsight or touching the real database.
# ============================================================================
T2="$(mktemp -d)"
trap 'rm -rf "$T2"' EXIT
make_sandbox "$T2"
make_dump "$T2" 150

cd "$T2"
if out="$(./bin/restore-db.sh --yes "$T2/fixture-dump.sql.gz" </dev/null 2>&1)"; then
  echo "FAIL: expected the real restore path to refuse an oversized dump too"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "max_locks_per_transaction" \
  || { echo "FAIL: refusal message does not name max_locks_per_transaction:"; echo "$out"; exit 1; }
grep -q createdb "$T2/hs.log" && { echo "FAIL: createdb was called on the real-restore path despite the refusal:"; cat "$T2/hs.log"; exit 1; }
grep -q '^stop hindsight$' "$T2/hs.log" && { echo "FAIL: hindsight was stopped despite the refusal:"; cat "$T2/hs.log"; exit 1; }
cd - >/dev/null
rm -rf "$T2"
trap - EXIT

# ============================================================================
# 3. A dump well under the budget must pass through this check and reach
#    the trial import normally. All indexes here land on the SAME table
#    (make_dump's fixture), so required = needed + busiest_table_count =
#    2 x needed -- 40 indexes gives required=80, under the 100-slot budget.
# ============================================================================
T3="$(mktemp -d)"
trap 'rm -rf "$T3"' EXIT
make_sandbox "$T3"
make_dump "$T3" 40

cd "$T3"
if ! out="$(./bin/restore-db.sh --drill "$T3/fixture-dump.sql.gz" </dev/null 2>&1)"; then
  echo "FAIL: expected --drill to pass with 40 indexes on one table (required ~80, under the 100-slot budget)"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -q "Drill OK" || { echo "FAIL: missing 'Drill OK':"; echo "$out"; exit 1; }
grep -q createdb "$T3/hs.log" || { echo "FAIL: expected createdb to have been called (trial import must have run):"; cat "$T3/hs.log"; exit 1; }
cd - >/dev/null
rm -rf "$T3"
trap - EXIT

# ============================================================================
# 4. 'hs exec' prints a VALID-LOOKING GUC value but the command itself
#    exits nonzero (e.g. a mid-restart docker/psql that still flushed
#    buffered output before dying) -- must refuse, never pass through on
#    the strength of the digit-format check alone, and never call
#    createdb/stop hindsight either.
# ============================================================================
T4="$(mktemp -d)"
trap 'rm -rf "$T4"' EXIT
make_sandbox "$T4"
make_dump "$T4" 40
cat > "$T4/bin/hs" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$T4/hs.log"
case "\$1" in
  stop|start)
    echo "fake-hs: VIOLATION: '\$1' called despite the lock-capacity refusal" >&2
    exit 9 ;;
  up|ps|url)
    exit 0 ;;
  exec)
    shift
    case "\$*" in
      *"DROP DATABASE"*)
        echo "fake-hs: VIOLATION: reached '\$*'" >&2
        exit 9 ;;
      *pg_isready*) exit 0 ;;
      *"show max_locks_per_transaction"*) echo 10; exit 1 ;;
      *"show max_connections"*) echo 20 ;;
      *"show max_prepared_transactions"*) echo 0 ;;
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
  *)
    exit 0 ;;
esac
EOF
chmod +x "$T4/bin/hs"

cd "$T4"
if out="$(./bin/restore-db.sh --drill "$T4/fixture-dump.sql.gz" </dev/null 2>&1)"; then
  echo "FAIL: expected --drill to refuse when 'hs exec' exits nonzero despite printing a valid-looking GUC value"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "hs exec exited 1" \
  || { echo "FAIL: refusal message does not name the nonzero hs exec exit code:"; echo "$out"; exit 1; }
grep -q createdb "$T4/hs.log" && { echo "FAIL: createdb was called despite the nonzero-exit GUC read:"; cat "$T4/hs.log"; exit 1; }
cd - >/dev/null
rm -rf "$T4"
trap - EXIT

echo ok
