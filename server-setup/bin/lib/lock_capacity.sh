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
  local mlpt maxconn maxprep capacity required v
  mlpt="$("$hs" exec -T db psql -U "$db_user" -d postgres -tAc 'show max_locks_per_transaction' 2>/dev/null | tr -d '[:space:]')"
  maxconn="$("$hs" exec -T db psql -U "$db_user" -d postgres -tAc 'show max_connections' 2>/dev/null | tr -d '[:space:]')"
  maxprep="$("$hs" exec -T db psql -U "$db_user" -d postgres -tAc 'show max_prepared_transactions' 2>/dev/null | tr -d '[:space:]')"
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
# pg_dump never emits either. "Busiest table" counts ALL of a table's
# indexes, constraint-backed or not, matching lib/dump.sh's own rationale:
# a query against that table locks every one of them, not just the
# non-constraint ones.
live_lock_counts() {  # live_lock_counts <hs> <db-user> <db-name>
  local hs="$1" db_user="$2" db_name="$3" needed busiest
  needed="$("$hs" exec -T db psql -U "$db_user" -d "$db_name" -tAc "
    SELECT
      (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND c.relkind IN ('r','p','S'))
      +
      (SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
         JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND NOT EXISTS (SELECT 1 FROM pg_constraint co WHERE co.conindid = i.indexrelid))
      +
      (SELECT count(*) FROM pg_constraint co JOIN pg_namespace n ON n.oid = co.connamespace
         WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
         AND co.contype IN ('p','u','f','x'));
  " 2>/dev/null | tr -d '[:space:]')"
  busiest="$("$hs" exec -T db psql -U "$db_user" -d "$db_name" -tAc "
    SELECT COALESCE(max(cnt), 0) FROM (
      SELECT count(*) cnt FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg_toast%'
        GROUP BY i.indrelid
    ) t;
  " 2>/dev/null | tr -d '[:space:]')"
  case "$needed" in '' | *[!0-9]*) echo "ERROR: could not read the live object count from db (got '$needed')" >&2; return 1 ;; esac
  case "$busiest" in '' | *[!0-9]*) echo "ERROR: could not read the live busiest-table count from db (got '$busiest')" >&2; return 1 ;; esac
  printf '%s %s\n' "$needed" "$busiest"
}
