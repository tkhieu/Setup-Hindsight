#!/bin/sh
# restore-db.sh's --lock-capacity-warn-only flag: an estimate-only lock-
# table-capacity refusal must never by itself block upgrade.sh's automatic
# rollback (do_auto_rollback already passes this flag on every rollback
# restore -- see upgrade.sh and test_upgrade_flags.sh's Scenario B). This
# tests the flag directly against restore-db.sh/check_lock_capacity: the
# exact same dump+config that --drill refuses outright must instead WARN
# and continue (exit 0, "Drill OK") once --lock-capacity-warn-only is
# given -- the mandatory trial import and single-transaction restore still
# protect the data regardless of this flag.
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

dump_header() {
  echo "--"; echo "-- PostgreSQL database dump"; echo "--"; echo
  printf '%s\n' '\restrict FAKEKEY00000000000000000000000000000000000000000000000000000'
  echo
  echo "SET statement_timeout = 0;"
  echo "SET client_encoding = 'UTF8';"
}
dump_footer() {
  echo "--"; echo "-- PostgreSQL database dump complete"; echo "--"; echo
  printf '%s\n' '\unrestrict FAKEKEY00000000000000000000000000000000000000000000000000000'
}

# make_over_capacity_dump <dir> -- one table with 200 indexes: needed=201,
# busiest=200, required=401. At mlpt=10, maxconn=20, maxprep=0 ->
# capacity=200, threshold=100 -- comfortably refused without the flag.
make_over_capacity_dump() {
  dir="$1"
  {
    dump_header
    echo "CREATE TABLE t (id bigint);"
    i=0
    while [ "$i" -lt 200 ]; do
      i=$((i + 1))
      echo "CREATE INDEX ix_$i ON t USING btree (id);"
    done
    dump_footer
  } > "$dir/fixture-dump.sql"
  gzip -c "$dir/fixture-dump.sql" > "$dir/fixture-dump.sql.gz"
}

run_drill() {  # run_drill <dir> [extra-args...]
  dir="$1"; shift
  ( cd "$dir" && ./bin/restore-db.sh --drill "$@" "$dir/fixture-dump.sql.gz" </dev/null 2>&1 )
}

# ============================================================================
# 1. Without --lock-capacity-warn-only: refused, as before.
# ============================================================================
T1="$(mktemp -d)"
trap 'rm -rf "$T1"' EXIT
make_sandbox "$T1" 10 20 0
make_over_capacity_dump "$T1"

if out1="$(run_drill "$T1")"; then
  echo "FAIL: expected the over-capacity dump to be refused without --lock-capacity-warn-only"
  echo "$out1"
  exit 1
fi
printf '%s\n' "$out1" | grep -qi "max_locks_per_transaction" || { echo "$out1"; echo "FAIL: missing the capacity error"; exit 1; }
rm -rf "$T1"
trap - EXIT
echo "ok - the over-capacity dump is refused without --lock-capacity-warn-only"

# ============================================================================
# 2. The SAME dump and config WITH --lock-capacity-warn-only: must WARN
#    (not refuse) and continue through to "Drill OK".
# ============================================================================
T2="$(mktemp -d)"
trap 'rm -rf "$T2"' EXIT
make_sandbox "$T2" 10 20 0
make_over_capacity_dump "$T2"

if ! out2="$(run_drill "$T2" --lock-capacity-warn-only)"; then
  echo "FAIL: expected the SAME over-capacity dump to be accepted (warn-only) with --lock-capacity-warn-only"
  echo "$out2"
  exit 1
fi
printf '%s\n' "$out2" | grep -qi "WARNING.*max_locks_per_transaction\|max_locks_per_transaction.*WARNING" \
  || printf '%s\n' "$out2" | grep -qi "WARNING" \
  || { echo "$out2"; echo "FAIL: missing a WARNING about the lock-table capacity estimate"; exit 1; }
printf '%s\n' "$out2" | grep -q "Drill OK" || { echo "$out2"; echo "FAIL: missing 'Drill OK' -- the estimate alone must not block a warn-only restore"; exit 1; }
rm -rf "$T2"
trap - EXIT
echo "ok - the same over-capacity dump warns and continues (Drill OK) with --lock-capacity-warn-only"
