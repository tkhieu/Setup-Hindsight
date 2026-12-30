#!/bin/sh
# A single-transaction restore accumulates a lock for every object the
# dump creates (see check_lock_capacity's own comment in bin/restore-db.sh
# and compose.yaml's own comment on db.command for the measured numbers).
# The dump's OWN object count alone is not what makes 64 fail for this
# schema -- measured in a scratch container, 64 tolerates up to 7356
# plain objects, or up to 14708 real HNSW indexes on one table, well
# above this schema's ~3065 objects. The ADDED live-concurrency term (a
# concurrent session querying the dump's busiest table locks every one of
# its indexes too, on top of the import's own locks) is the most likely
# explanation for why the real restore failed at this config -- it
# reproduces the exact same error directly in
# tests/test_restore_lock_capacity_live_concurrency.sh, but how many
# concurrent sessions were actually touching that table at the moment of
# the real failure was never recorded, so this is evidence for the
# likeliest explanation, not proof of the real incident's actual cause
# (see check_lock_capacity's own comment in bin/restore-db.sh). This test only
# locks in that compose.yaml's db service raises max_locks_per_transaction
# well above the pgvector image's default (64) via its own `command:`,
# without replacing the image's normal entrypoint/startup (no entrypoint:
# override). Static parse only — does not invoke docker.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
COMPOSE="$SS/compose.yaml"

# Isolate the `db:` service block: from the "  db:" line up to (not
# including) the next line at the same (2-space) service-name indent.
db_block="$(awk '
  /^  db:$/ { grab=1; print; next }
  grab && /^  [a-zA-Z0-9_-]+:$/ { exit }
  grab { print }
' "$COMPOSE")"

[ -n "$db_block" ] || { echo "could not find a 'db:' service block in $COMPOSE"; exit 1; }

# Exactly 4-space indent only, same reasoning as test_compose_db_shm_size.sh:
# a direct key of the db service, not something nested under it.
cmd_line="$(printf '%s\n' "$db_block" | grep -E '^    command:' || true)"
[ -n "$cmd_line" ] || { echo "db service in compose.yaml has no command: as a direct key (max_locks_per_transaction is only settable at Postgres startup via -c or postgresql.conf)"; exit 1; }

printf '%s' "$cmd_line" | grep -q 'max_locks_per_transaction=' \
  || { echo "db service's command: does not set max_locks_per_transaction: $cmd_line"; exit 1; }

mlpt="$(printf '%s' "$cmd_line" | sed -E 's/.*max_locks_per_transaction=([0-9]+).*/\1/')"
[ -n "$mlpt" ] && [ "$mlpt" != "$cmd_line" ] || { echo "could not parse max_locks_per_transaction's value from: $cmd_line"; exit 1; }

IMAGE_DEFAULT=64
[ "$mlpt" -gt "$IMAGE_DEFAULT" ] || { echo "db max_locks_per_transaction ($mlpt) is not above the pgvector image's default ($IMAGE_DEFAULT) -- this is the exact setting value present during the real restore failure"; exit 1; }

# Sanity ceiling, not a hard product requirement: a value this large would
# almost certainly be a typo, and each unit costs real shared memory
# reserved at Postgres startup (see compose.yaml's own comment for the
# measured bytes-per-setting cost).
SANITY_CEILING=100000
[ "$mlpt" -le "$SANITY_CEILING" ] || { echo "db max_locks_per_transaction ($mlpt) looks like a typo"; exit 1; }

# The image's normal entrypoint/startup must stay untouched -- only the
# command (postgres's own argv) may be overridden to pass -c flags.
entrypoint_line="$(printf '%s\n' "$db_block" | grep -E '^    entrypoint:' || true)"
[ -z "$entrypoint_line" ] || { echo "db service now has an entrypoint: override ($entrypoint_line) -- this change must only add -c flags via command:, not replace the image's own entrypoint"; exit 1; }

echo "ok: db max_locks_per_transaction = $mlpt, no entrypoint override"
