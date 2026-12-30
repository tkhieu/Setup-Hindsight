#!/bin/sh
# Offline (no live database needed) regression guard for lib/lock_capacity.sh's
# live_lock_counts: the "non-constraint index" term must only exclude an
# index backed by a constraint that actually OWNS and creates it --
# contype IN ('p','u','x'). A FOREIGN KEY's own conindid instead points at
# the index it relies on for uniqueness on the REFERENCED table (which the
# FK did not create and does not own) -- if that filter ever regressed back
# to excluding ANY contype (or dropped the contype restriction entirely),
# a standalone unique index referenced by a foreign key would be silently
# excluded from the live count even though pg_dump still emits a separate
# CREATE [UNIQUE] INDEX statement for it, under-counting the live catalog
# relative to a dump of the exact same database -- the dangerous direction
# for a preflight that exists to refuse BEFORE that dump is even taken.
#
# This only checks the SQL text in the script, not real query behavior
# against a database -- see docs/PLAYBOOK.md §6 for the real pgvector
# container verification this fix was checked against.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
LC="$SS/bin/lib/lock_capacity.sh"

[ -f "$LC" ] || { echo "FAIL: $LC not found"; exit 1; }

line="$(grep -n "conindid = i.indexrelid" "$LC" | head -1)"
[ -n "$line" ] || { echo "FAIL: no conindid-based exclusion found in $LC"; exit 1; }

printf '%s\n' "$line" | grep -q "contype IN ('p','u','x')" \
  || { echo "FAIL: the conindid exclusion is not restricted to contype IN ('p','u','x'):"; echo "$line"; exit 1; }

if printf '%s\n' "$line" | grep -q "'f'"; then
  echo "FAIL: the conindid exclusion still includes contype 'f' (foreign key) -- this would under-count a standalone unique index referenced by an FK:"
  echo "$line"
  exit 1
fi

echo "ok - live_lock_counts' conindid exclusion is restricted to contype IN ('p','u','x'), never 'f'"
