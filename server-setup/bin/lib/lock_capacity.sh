#!/usr/bin/env bash
# Shared lock-table-capacity arithmetic, used by TWO different callers that
# each count "lock-worthy objects" from a DIFFERENT source:
#   - bin/restore-db.sh's check_lock_capacity: counts a DUMP's own
#     CREATE TABLE/INDEX/SEQUENCE and ADD CONSTRAINT statements (see
#     lib/dump.sh's count_dump_lock_objects).
#   - bin/upgrade.sh: counts the LIVE database's current catalog (see
#     live_lock_counts below) -- it needs this BEFORE stopping hindsight or
#     taking the pre-upgrade backup, when there is no dump yet to count.
# Both then need the exact same formula and the exact same
# max_locks_per_transaction/max_connections/max_prepared_transactions
# reads -- kept here once instead of twice, so the two checks can never
# quietly drift apart. Each caller still decides and words what to DO with
# the result (refuse outright, or warn and continue) -- the two situations
# ("this dump would exceed it" vs "the live database already has more
# objects than half of it") read naturally differently.

# Bounds every GUC/catalog read below so a hung docker/psql -- not just a
# clean connection refusal -- cannot hang either caller forever.
# bin/upgrade.sh's own preflight runs BEFORE anything is touched: if a
# read here hangs instead of failing, its exit-4 "nothing was touched,
# refusing" notification never fires either, and the caller just looks
# stuck. -k: if the local `hs exec` process itself ignores TERM, KILL it
# that many seconds later -- the timeout must be final, same reasoning as
# bin/upgrade.sh's own --smoke timeout (`timeout -k 30 ...`).
LOCK_CAPACITY_READ_TIMEOUT="${HINDSIGHT_LOCK_CAPACITY_READ_TIMEOUT:-30}"
LOCK_CAPACITY_READ_KILL_AFTER="${HINDSIGHT_LOCK_CAPACITY_READ_KILL_AFTER:-10}"

# lock_capacity_assess <hs> <db-user> <needed> <busiest-table-count> --
# prints "<capacity> <required> <mlpt> <maxconn> <maxprep>" (one line, five
# space-separated non-negative integers) on success; prints nothing and
# returns 1 if a GUC could not be read as a valid integer. Callers compare
# $required against $(( capacity / 2 )) themselves -- see
# bin/restore-db.sh's check_lock_capacity and bin/upgrade.sh for why: one
# concurrent live session querying the dump/catalog's busiest table is
# modelled as an ADDITIVE term on top of the objects being counted (added
# to $needed before this function is even called), not something this
# function itself adds a second time.
lock_capacity_assess() {  # lock_capacity_assess <hs> <db-user> <needed> <busiest-table-count>
  local hs="$1" db_user="$2" needed="$3" busiest="$4"
  local mlpt maxconn maxprep capacity required v rc
  # `set -o pipefail` inside each command substitution's OWN subshell makes
  # $? below reflect `hs exec`/psql's own exit code too, not just `tr`'s --
  # without it, a hung/crashed/mid-restart `hs exec` that happens to print
  # nothing (or, worse, some valid-looking leftover digits) while itself
  # exiting nonzero would be invisible: set -e never sees it (it's inside a
  # command substitution), and the digit-format check below can't tell a
  # failed read that printed numbers from a real one.
  mlpt="$(set -o pipefail; timeout -k "$LOCK_CAPACITY_READ_KILL_AFTER" "$LOCK_CAPACITY_READ_TIMEOUT" "$hs" exec -T db psql -U "$db_user" -d postgres -tAc 'show max_locks_per_transaction' 2>/dev/null | tr -d '[:space:]')"; rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: could not read max_locks_per_transaction from db (hs exec exited $rc; 124 = exceeded ${LOCK_CAPACITY_READ_TIMEOUT}s) -- cannot check lock-table capacity" >&2; return 1; }
  maxconn="$(set -o pipefail; timeout -k "$LOCK_CAPACITY_READ_KILL_AFTER" "$LOCK_CAPACITY_READ_TIMEOUT" "$hs" exec -T db psql -U "$db_user" -d postgres -tAc 'show max_connections' 2>/dev/null | tr -d '[:space:]')"; rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: could not read max_connections from db (hs exec exited $rc; 124 = exceeded ${LOCK_CAPACITY_READ_TIMEOUT}s) -- cannot check lock-table capacity" >&2; return 1; }
  maxprep="$(set -o pipefail; timeout -k "$LOCK_CAPACITY_READ_KILL_AFTER" "$LOCK_CAPACITY_READ_TIMEOUT" "$hs" exec -T db psql -U "$db_user" -d postgres -tAc 'show max_prepared_transactions' 2>/dev/null | tr -d '[:space:]')"; rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: could not read max_prepared_transactions from db (hs exec exited $rc; 124 = exceeded ${LOCK_CAPACITY_READ_TIMEOUT}s) -- cannot check lock-table capacity" >&2; return 1; }
  # Checked individually, never as a concatenated string -- see
  # bin/restore-db.sh's original comment on why (an empty value can hide
  # behind another's valid digits once concatenated).
  for v in mlpt maxconn maxprep; do
    case "${!v}" in
      '' | *[!0-9]*)
        echo "ERROR: could not read a valid $v setting from db (got '${!v}') -- cannot check lock-table capacity" >&2
        return 1
        ;;
    esac
  done
  capacity=$(( mlpt * (maxconn + maxprep) ))
  required=$(( needed + busiest ))
  printf '%s %s %s %s %s\n' "$capacity" "$required" "$mlpt" "$maxconn" "$maxprep"
}

# live_lock_counts <hs> <db-user> <db-name> -- prints "<needed> <busiest>"
# (two space-separated non-negative integers, one line) counted from the
# database's CURRENT catalog instead of a dump: bin/upgrade.sh needs this
# BEFORE stopping hindsight or taking the pre-upgrade backup, when no dump
# exists yet. Counts the same four object kinds count_dump_lock_objects
# does from a dump (lib/dump.sh): ordinary/partitioned tables and
# sequences, non-constraint indexes, and PRIMARY KEY/UNIQUE/FOREIGN
# KEY/EXCLUDE constraints (contype p/u/f/x -- pg_dump emits every one of
# those as "ALTER TABLE ... ADD CONSTRAINT ...", matched by the dump-based
# count's own "^    ADD CONSTRAINT" pattern regardless of which of the
# four it is) -- excluding pg_catalog/information_schema/pg_toast, which
# pg_dump never emits either. The "non-constraint index" term's own
# exclusion (an index backed by a constraint, already counted in the
# constraint term above, so not counted twice) is restricted to
# contype IN ('p','u','x') -- only those three actually OWN and create
# the index they're matched to by conindid. A FOREIGN KEY's conindid
# instead points at the index it relies on for uniqueness on the
# REFERENCED table, which that FK did not create and does not own --
# pg_dump still emits a separate CREATE [UNIQUE] INDEX for it regardless
# of whether an FK happens to reference it, so excluding it here would
# under-count relative to the dump whenever a standalone unique index
# is referenced by a foreign key. Confirmed against a REAL pg_dump
# (pgvector/pgvector:pg18, 2026-12-30) of a schema built to exercise
# exactly this: a standalone UNIQUE INDEX referenced by a separate
# table's FOREIGN KEY, plus a partitioned table with its own cascaded
# per-partition indexes -- this query and count_dump_lock_objects agreed
# exactly (needed=12 both ways); the pre-fix query (excluding ANY
# constraint's conindid, not just p/u/x) under-counted at 11. "Busiest
# table" counts ALL of a table's indexes, constraint-backed or not,
# matching lib/dump.sh's own rationale:
# a query against that table locks every one of them, not just the
# non-constraint ones.
live_lock_counts() {  # live_lock_counts <hs> <db-user> <db-name>
  local hs="$1" db_user="$2" db_name="$3" needed busiest rc
  # `set -o pipefail` inside each command substitution's OWN subshell, same
  # reason and rationale as lock_capacity_assess's own reads above -- $?
  # below must reflect `hs exec`/psql's own exit code, not just `tr`'s.
  needed="$(set -o pipefail; timeout -k "$LOCK_CAPACITY_READ_KILL_AFTER" "$LOCK_CAPACITY_READ_TIMEOUT" "$hs" exec -T db psql -U "$db_user" -d "$db_name" -tAc "
    SELECT
      (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND c.relkind IN ('r','p','S'))
      +
      (SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
         JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND NOT EXISTS (SELECT 1 FROM pg_constraint co WHERE co.conindid = i.indexrelid AND co.contype IN ('p','u','x')))
      +
      (SELECT count(*) FROM pg_constraint co JOIN pg_namespace n ON n.oid = co.connamespace
         WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND co.contype IN ('p','u','f','x'));
  " 2>/dev/null | tr -d '[:space:]')"; rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: could not read the live object count from db (hs exec exited $rc; 124 = exceeded ${LOCK_CAPACITY_READ_TIMEOUT}s)" >&2; return 1; }
  busiest="$(set -o pipefail; timeout -k "$LOCK_CAPACITY_READ_KILL_AFTER" "$LOCK_CAPACITY_READ_TIMEOUT" "$hs" exec -T db psql -U "$db_user" -d "$db_name" -tAc "
    SELECT COALESCE(max(cnt), 0) FROM (
      SELECT count(*) cnt FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
        GROUP BY i.indrelid
    ) t;
  " 2>/dev/null | tr -d '[:space:]')"; rc=$?
  [ "$rc" -eq 0 ] || { echo "ERROR: could not read the live busiest-table count from db (hs exec exited $rc; 124 = exceeded ${LOCK_CAPACITY_READ_TIMEOUT}s)" >&2; return 1; }
  case "$needed" in '' | *[!0-9]*) echo "ERROR: could not read the live object count from db (got '$needed')" >&2; return 1 ;; esac
  case "$busiest" in '' | *[!0-9]*) echo "ERROR: could not read the live busiest-table count from db (got '$busiest')" >&2; return 1 ;; esac
  printf '%s %s\n' "$needed" "$busiest"
}
