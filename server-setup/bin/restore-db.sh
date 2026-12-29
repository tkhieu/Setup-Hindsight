#!/usr/bin/env bash
# Single source of truth for restoring the Hindsight Postgres database — a
# real restore (replaces the live DB) and a drill (throwaway DB, never
# touches the live DB or app) both go through this script, and both go
# through the SAME trial-import check before anything destructive: a dump
# that is gzip-valid SQL but fails to import, or imports but is missing
# core tables, must never reach the real database. The real-restore path
# runs that exact check into its own throwaway DB first — it is not
# "trust gzip -t and go".
#
# Usage:
#   bin/restore-db.sh [--yes] [--no-start] <source>
#   bin/restore-db.sh --drill [--drill-full] <source>
#
# <source> is one of:
#   r2:latest[:6h|daily|weekly|monthly]   newest snapshot in that R2 tier (default: 6h)
#   r2:<key>                              exact R2 object key, e.g. r2:db/weekly/20260901T000000Z.sql.gz
#   <path>                                local *-db.sql.gz file
#
# --yes         skip the confirmation prompt (for scripted/rollback use)
# --no-start    restore but leave hindsight stopped (used by bin/upgrade.sh's
#               rollback, which starts the OLD image itself afterwards)
# --drill       restore into a throwaway `restoretest_<ts>_<pid>` database,
#               assert core Hindsight tables exist and 'banks' has rows
#               (HINDSIGHT_DRILL_MIN_ROWS, default 1; others are
#               existence-only), then always drop it again — never touches
#               the real database or app.
# --drill-full  on top of --drill: also boot a temporary hindsight container
#               against the drill database on a spare 127.0.0.1 port, wait
#               for /health, and compare its bank count to the live instance's.
set -euo pipefail

CONFIG_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
# shellcheck disable=SC1091
. "$CONFIG_DIR/bin/lib/env.sh"
# shellcheck disable=SC1091
. "$CONFIG_DIR/bin/lib/dump.sh"
# shellcheck disable=SC1091
. "$CONFIG_DIR/bin/lib/lock.sh"
HS="$CONFIG_DIR/bin/hs"

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ask() { read -r -p "$1 [y/N] " a; [ "$a" = y ] || [ "$a" = Y ]; }

YES=0
NO_START=0
DRILL=0
DRILL_FULL=0
SOURCE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=1 ;;
    --no-start) NO_START=1 ;;
    --drill) DRILL=1 ;;
    --drill-full) DRILL=1; DRILL_FULL=1 ;;
    -*) echo "unknown flag: $1" >&2; exit 1 ;;
    *) SOURCE="$1" ;;
  esac
  shift
done
[ -n "$SOURCE" ] || { echo "usage: restore-db.sh [--yes] [--no-start] <source>   (or --drill [--drill-full] <source>)" >&2; exit 1; }

# Taken for real restore AND --drill alike (incl. as upgrade.sh's
# auto-rollback child, or the monthly drill timer) — serializes against
# every other backup/restore/upgrade/check-upstream run.
acquire_ops_lock "$CONFIG_DIR"

set -a
# shellcheck disable=SC1091
. "$CONFIG_DIR/base.env"
# shellcheck disable=SC1091
[ -f "$CONFIG_DIR/secrets.env" ] && . "$CONFIG_DIR/secrets.env"
set +a

DB_USER="${HINDSIGHT_DB_USER:-hindsight_user}"
DB_NAME="${HINDSIGHT_DB_NAME:-hindsight_db}"

# ---- resolve <source> to an R2 key or a local path ------------------------
R2_KEY=""
LOCAL_PATH=""
case "$SOURCE" in
  r2:*)
    RCLONE="${RCLONE_BIN:-$HOME/.local/bin/rclone}"
    [ -x "$RCLONE" ] || { echo "rclone not found at $RCLONE — run bin/install-systemd.sh" >&2; exit 1; }
    for v in R2_BUCKET RCLONE_CONFIG_R2_ENDPOINT RCLONE_CONFIG_R2_ACCESS_KEY_ID RCLONE_CONFIG_R2_SECRET_ACCESS_KEY; do
      [ -n "${!v:-}" ] || { echo "missing required var: $v (see secrets.env.example)" >&2; exit 1; }
    done
    case "$SOURCE" in
      r2:latest | r2:latest:*)
        tier="${SOURCE#r2:latest}"
        tier="${tier#:}"
        tier="${tier:-6h}"
        case "$tier" in
          6h | daily | weekly | monthly) ;;
          *) echo "invalid tier: $tier (want 6h|daily|weekly|monthly)" >&2; exit 1 ;;
        esac
        name="$("$RCLONE" lsf "r2:$R2_BUCKET/db/$tier/" --files-only --include '*.sql.gz' 2>/dev/null | sort | tail -1)"
        [ -n "$name" ] || { echo "no snapshot found under db/$tier/" >&2; exit 1; }
        R2_KEY="db/$tier/$name"
        ;;
      *)
        R2_KEY="${SOURCE#r2:}"
        ;;
    esac
    ;;
  *)
    LOCAL_PATH="$SOURCE"
    [ -f "$LOCAL_PATH" ] || { echo "not found: $LOCAL_PATH" >&2; exit 1; }
    ;;
esac

# ---- 1. fetch to a temp file (always cleaned up) --------------------------
# Traps installed FIRST, before anything that touches the filesystem (the
# dump-tmp dir resolution, the stale sweep, mktemp itself) -- every
# variable do_cleanup_restore touches is initialised below so cleanup is
# safe under `set -u` however early a signal lands, including before TMP
# is ever assigned a real path.
TMP=""
TRIAL_DB=""
TRIAL_CREATED=0
DRILL_CID=""
# shellcheck disable=SC2329  # invoked by the EXIT trap (and the signal traps below)
do_cleanup_restore() {  # do_cleanup_restore <incoming-status> -- returns the (possibly escalated) status
  local status="$1"
  if [ -n "$DRILL_CID" ]; then
    docker rm -f "$DRILL_CID" >/dev/null 2>&1 || echo "WARNING: could not remove drill-full container $DRILL_CID — remove it manually: docker rm -f $DRILL_CID" >&2
  fi
  if [ "$TRIAL_CREATED" = 1 ]; then
    if ! "$HS" exec -T db dropdb -U "$DB_USER" --if-exists "$TRIAL_DB"; then
      echo "ERROR: dropping $TRIAL_DB failed — drop it manually: hs exec -T db dropdb -U $DB_USER $TRIAL_DB" >&2
      status=1
    fi
  fi
  if [ -n "$TMP" ] && ! rm -f "$TMP"; then
    echo "ERROR: removing temporary dump $TMP failed" >&2
    status=1
  fi
  # rclone's own temp file for the R2 fetch below ("$TMP.<suffix>.partial",
  # see the fetch step's comment) -- removed on EVERY exit path, not only a
  # clean one, so a fetch interrupted by one of the signals this script
  # traps never leaves it behind for sweep_stale_dump_tmp to find on the
  # NEXT run. "$TMP" itself is quoted (it can contain a space, e.g. a
  # TMPDIR override with one) -- only the trailing `.*.partial` is a bare
  # glob, so word-splitting never touches $TMP's own value.
  if [ -n "$TMP" ]; then
    rm -f -- "$TMP".*.partial || true
  fi
  if [ "$DRILL" = 1 ] && [ "$status" -eq 0 ]; then
    echo
    echo "Drill OK — $TRIAL_DB dropped."
  fi
  return "$status"
}
cleanup_restore() {
  local status=$?
  do_cleanup_restore "$status"
  exit "$?"
}
trap cleanup_restore EXIT

# TERM/INT/HUP are trapped explicitly, not left to bash's untrapped-signal
# default, so cleanup (dropping TRIAL_DB, removing the drill-full
# container, removing TMP) is guaranteed regardless of shell/version
# quirks, and — critically — so execution never resumes past the
# interruption point: this covers the `timeout`-wrapped path from
# bin/upgrade.sh's auto-rollback and systemd's TimeoutStartSec exactly as
# it covers a plain signal. SIGKILL can't be trapped at all: TMP's own
# leftover from a SIGKILL'd run (including the sliver between mktemp
# creating its file and the shell capturing its name below) is what
# sweep_stale_dump_tmp (right after DUMP_DIR is resolved) cleans up on the
# NEXT run -- but that sweep only ever removes dump-shaped temp files, so
# TRIAL_DB/DRILL_CID from a SIGKILL'd run are NOT touched by it and remain
# a pre-existing gap this change does not newly introduce or attempt to
# close.
on_restore_signal() {  # on_restore_signal <TERM|INT|HUP>
  local sig="$1" code
  trap - EXIT INT TERM HUP
  case "$sig" in
    TERM) code=143 ;;
    INT) code=130 ;;
    *) code=129 ;;
  esac
  echo "ERROR: restore-db.sh interrupted by SIG$sig — dropping any trial database/drill-full container and removing the temp dump now." >&2
  do_cleanup_restore "$code"
  exit "$?"
}
trap 'on_restore_signal TERM' TERM
trap 'on_restore_signal INT' INT
trap 'on_restore_signal HUP' HUP

DUMP_DIR="$(dump_tmp_dir "$CONFIG_DIR")" || exit 1
DUMP_TMP_NAME_PREFIX="$(dump_tmp_name_prefix "$CONFIG_DIR")" || exit 1
sweep_stale_dump_tmp "$DUMP_DIR" "$DUMP_TMP_NAME_PREFIX"
TMP="$(mktemp "$(dump_tmp_mktemp_template "$DUMP_DIR" "$DUMP_TMP_NAME_PREFIX")")"
chmod 600 "$TMP"

if [ -n "$R2_KEY" ]; then
  say "Fetching r2:$R2_BUCKET/$R2_KEY"
  # rclone's local backend does not write $TMP directly: confirmed
  # empirically against the pinned build (rclone-current-linux-*, per
  # bin/install-systemd.sh; verified on v1.76.1, including watching its
  # mode mid-transfer under a throttled --bwlimit copy), it writes a
  # SEPARATE file ("$TMP.<8-char-suffix>.partial") whose mode comes from
  # THIS PROCESS's umask at the moment rclone creates it -- not $TMP's
  # pre-existing mode -- and renames that OVER $TMP on success, which
  # replaces $TMP's own permission bits with the partial file's too. Under
  # this script's default umask that file (and so, briefly, $TMP itself)
  # is group/world-readable for the WHOLE transfer, not just a moment.
  # `umask 077` scoped to just this command (subshell, so the rest of the
  # script keeps its own umask) makes rclone create the partial file 0600
  # from the start; the `chmod 600` after is kept as a backstop for the
  # final file, not a replacement for it.
  ( umask 077; "$RCLONE" copyto "r2:$R2_BUCKET/$R2_KEY" "$TMP" )
  chmod 600 "$TMP"
else
  say "Using local file $LOCAL_PATH"
  cp "$LOCAL_PATH" "$TMP"
fi

# ---- 2. verify BEFORE touching anything ------------------------------------
[ -s "$TMP" ] || { echo "ERROR: fetched file is empty" >&2; exit 1; }
gunzip -t "$TMP" || { echo "ERROR: dump is corrupt (gunzip -t failed)" >&2; exit 1; }
echo "    ok: $(stat -c%s "$TMP") bytes, gzip-valid"

say "Validating dump structure"
# gzip -t only proves the bytes are a valid gzip stream — a gzip-valid file
# full of plain-text garbage (not SQL at all) passes that and nothing else
# catches it before this. assert_valid_pg_dump (bin/lib/dump.sh) checks the
# exact pg_dump completion trailer instead of trusting the compression
# layer alone.
assert_valid_pg_dump "$TMP" \
  || { echo "ERROR: dump is not a complete pg_dump output (missing/mismatched completion trailer) — refusing to import it anywhere, including a trial." >&2; exit 1; }
echo "    ok: looks like a complete pg_dump"

# ---- core-table check shared by the drill path and the real path's own
# mandatory trial import (see trial_import_and_check below) -----------------
# Confirmed table names and schema: hindsight_api/models.py
# __tablename__ = banks/memory_units/entities/documents.
#
# Existence is checked unconditionally for all four — that catches a
# corrupt dump or a schema mismatch regardless of how much data is in it.
# This is the ONLY check applied to memory_units/entities/documents: all
# three are existence-only, never row-count gated, because every one of
# them can be legitimately empty on a perfectly healthy dump —
#   - memory_units: PUT /v1/default/banks/{id} creates a bank with zero
#     memories; PLAYBOOK.md documents this as expected, not broken.
#   - entities: Entity rows come from a separate extraction step over
#     memory_units' content (models.py: Entity.bank_id, UnitEntity join
#     table) — content that yields no identifiable named entities is
#     normal.
#   - documents: MemoryUnit.document_id is nullable with no NOT NULL
#     constraint tying every memory unit to a document row.
#
# 'banks' is the one exception, and the ONLY row-count gate in this check:
# HINDSIGHT_DRILL_MIN_ROWS (default 1) is the minimum number of banks a
# dump must have — the "does this look like a used instance" check. Set it
# to 0 for a genuinely fresh install that has never had a bank created;
# there is no other knob here, and no other table is ever compared
# against it. Applies identically whether this runs as part of --drill or
# as part of the real restore's own mandatory pre-flight check below.
check_core_tables() {  # check_core_tables <db-name>
  local db="$1" table count min_rows banks_count=0
  min_rows="${HINDSIGHT_DRILL_MIN_ROWS:-1}"
  for table in banks memory_units entities documents; do
    count="$("$HS" exec -T db psql -U "$DB_USER" -d "$db" -tAc "SELECT count(*) FROM $table;" 2>/dev/null | tr -d '[:space:]')"
    if [ -z "$count" ]; then
      echo "ERROR: table '$table' missing or unreadable in the restored dump" >&2
      return 1
    fi
    echo "    $table: $count rows"
    [ "$table" = banks ] && banks_count="$count"
  done
  if [ "$banks_count" -lt "$min_rows" ]; then
    echo "ERROR: 'banks' has $banks_count row(s) (< HINDSIGHT_DRILL_MIN_ROWS=$min_rows) — restored dump looks like an unused instance (set HINDSIGHT_DRILL_MIN_ROWS=0 for a genuinely fresh install)" >&2
    return 1
  fi
}

# Imports $TMP into a brand-new throwaway `restoretest_<ts>_<pid>` database
# and runs check_core_tables against it. Sets TRIAL_DB/TRIAL_CREATED (the
# EXIT trap above drops it on any exit, including an unexpected one) —
# callers that want it gone sooner than script-exit drop it explicitly
# themselves afterward. Never touches anything but its own throwaway db.
trial_import_and_check() {
  TRIAL_DB="restoretest_$(date +%s)_$$"
  say "Trial import -> $TRIAL_DB (throwaway, never the real database)"

  "$HS" exec -T db createdb -U "$DB_USER" "$TRIAL_DB" || return 1
  TRIAL_CREATED=1

  if ! gunzip -c "$TMP" | "$HS" exec -T db psql -v ON_ERROR_STOP=1 -1 -f - -U "$DB_USER" -d "$TRIAL_DB" -q; then
    echo "ERROR: trial import into $TRIAL_DB failed" >&2
    return 1
  fi

  say "Checking core tables"
  check_core_tables "$TRIAL_DB"
}

# Shared by --drill and the real restore (called below, before either
# branch's own trial_import_and_check): bin/restore-db.sh never drops -1
# (see step 10) -- every CREATE TABLE/INDEX/SEQUENCE and every PRIMARY
# KEY/UNIQUE constraint the dump creates takes its own lock for the rest
# of that ONE transaction, never released until it commits or the whole
# thing rolls back.
#
# The dump's own object count is NOT the whole story, and checking only
# that under-refuses: on the real incident this check exists for, the
# live catalog counted 3065 lock-worthy objects (33 tables, 2 sequences,
# 2969 non-constraint indexes, 61 constraints) against a nominal capacity
# of 6400 (max_locks_per_transaction 64 x max_connections 100) -- half of
# that, 3200, is comfortably above 3065, yet the real restore at exactly
# that config failed with "out of shared memory". The missing term is the
# LIVE APP: one live session was observed holding ~2900 locks at once,
# because Postgres's planner takes an AccessShareLock on EVERY index of a
# table it plans a query against, not just the one it picks -- so any
# session touching the dump's busiest table (here, the ~2900-index
# memory_units) adds roughly that many MORE locks, system-wide, on top of
# whatever the restore's own transaction is holding. This is modelled as
# at least one such concurrent session, which is why the check below adds
# the busiest single table's own index count to the dump's total before
# comparing against capacity -- not because exactly one session is
# assumed to run, but because the production incident shows even one is
# enough, and a static, defensible floor beats sampling pg_locks at one
# instant (a momentary sample proves nothing about the NEXT moment).
#
# Measured with no concurrency modelled (scratch pgvector/pgvector:pg18,
# max_locks_per_transaction 64, max_connections 100, one transaction):
# ~7200 cheap objects (empty tables) succeed, ~7400 fail; ~14600+ real
# partial HNSW indexes on ONE table succeed up to that point, fail just
# above it -- these two object types do NOT cost the same number of lock
# slots (roughly double for real indexes), and that gap's exact cause is
# not verified, so it is not explained further here.
#
# The concurrency mechanism this check models WAS reproduced directly:
# with a real ~2900-index table and K concurrent sessions each holding
# one open transaction against it (query planned, never committed) while
# a separate single transaction creates 3000 real partial HNSW indexes on
# another table -- at max_locks_per_transaction=64, K=9 succeeds, K=10
# fails with the exact error above (reproduced twice); at 1024, the same
# scenario still succeeds up to K=95 (near this scratch container's own
# max_connections=100 ceiling -- no failure boundary found within what
# that many real connections can even test). See docs/PLAYBOOK.md §6
# "Lock-table capacity" for the full numbers and reproduction details.
check_lock_capacity() {  # check_lock_capacity <dump-file>
  local dump="$1" needed busiest_table_count required mlpt maxconn maxprep capacity margin_divisor=2 concurrent_sessions=1 v
  # Every top-level CREATE TABLE/INDEX/SEQUENCE statement pg_dump emits
  # starts at column 0 on its own line; a PRIMARY KEY/UNIQUE constraint is
  # instead "ALTER TABLE ONLY ...\n    ADD CONSTRAINT ..." (confirmed
  # against a real pg_dump of this schema) — the four-space-indented
  # continuation line is what's matched for those, not the ALTER TABLE
  # line itself (which also fires harmlessly for OWNER/comment-only ALTER
  # TABLE statements that lock an EXISTING, already-counted table, not a
  # new object, and would make this an overcount rather than the intended
  # conservative-but-realistic estimate). `grep -c` drains the whole
  # stream either way, so this stays bounded in memory regardless of dump
  # size; `|| true` only guards grep's own "zero matches" exit status (1),
  # which would otherwise trip `set -e` even though $needed is still
  # correctly "0" (a fresh install's dump, with no indexes yet).
  needed="$(gunzip -c "$dump" 2>/dev/null \
    | grep -c -E '^CREATE (TABLE|SEQUENCE|(UNIQUE )?INDEX)\b|^    ADD CONSTRAINT\b' \
    || true)"
  [ -n "$needed" ] || needed=0
  # A dump creating literally nothing new (e.g. a genuinely fresh,
  # schema-less install — HINDSIGHT_DRILL_MIN_ROWS=0's own use case)
  # cannot exhaust the lock table on its own no matter how small the
  # current setting is: skip querying it at all, rather than refuse (or
  # need a reachable db with these exact GUCs) for a dump this trivial.
  [ "$needed" -gt 0 ] || return 0

  # The busiest single table's own index count — a second pass over the
  # dump, cheap relative to the import itself. Table name is captured from
  # the text right after " ON ", not by word position, so it matches
  # whether or not "UNIQUE" is present between CREATE and INDEX. `sort -rn`
  # on the per-table counts and taking the first line gives the max
  # without needing a separate max-tracking loop.
  busiest_table_count="$(gunzip -c "$dump" 2>/dev/null \
    | sed -nE 's/^CREATE( UNIQUE)? INDEX [^ ]+ ON ([^ ]+).*/\2/p' \
    | sort | uniq -c | sort -rn | awk 'NR==1{print $1}')"
  [ -n "$busiest_table_count" ] || busiest_table_count=0

  mlpt="$("$HS" exec -T db psql -U "$DB_USER" -d postgres -tAc 'show max_locks_per_transaction' 2>/dev/null | tr -d '[:space:]')"
  maxconn="$("$HS" exec -T db psql -U "$DB_USER" -d postgres -tAc 'show max_connections' 2>/dev/null | tr -d '[:space:]')"
  maxprep="$("$HS" exec -T db psql -U "$DB_USER" -d postgres -tAc 'show max_prepared_transactions' 2>/dev/null | tr -d '[:space:]')"
  # Checked individually, never as a concatenated "$mlpt$maxconn$maxprep"
  # string — concatenating first would let one empty value hide behind
  # another's valid digits (e.g. mlpt="" + maxconn="100" + maxprep="0"
  # reads back as the all-digit "1000").
  for v in mlpt maxconn maxprep; do
    case "${!v}" in
      '' | *[!0-9]*)
        echo "ERROR: could not read a valid $v setting from db (got '${!v}') — cannot check lock-table capacity before this restore" >&2
        return 1
        ;;
    esac
  done
  capacity=$(( mlpt * (maxconn + maxprep) ))
  # The dump's own transaction (needed) PLUS at least one concurrent live
  # session querying the busiest table it restores (busiest_table_count) —
  # see this function's own leading comment for why one session is the
  # modelled floor, not an upper bound.
  required=$(( needed + concurrent_sessions * busiest_table_count ))

  # Only half of the nominal capacity is budgeted to this required total:
  # the other half is headroom for whatever ELSE is already holding locks
  # on this server beyond the one concurrent session already modelled
  # above. This is deliberately the plain, documented
  # max_locks_per_transaction x (max_connections + max_prepared_transactions)
  # formula, not the larger figure this change's own measurement found
  # Postgres will actually tolerate in practice (compose.yaml) — the gap
  # between the two IS the margin, not a reason to shrink it further.
  if [ "$required" -gt "$(( capacity / margin_divisor ))" ]; then
    cat >&2 <<MSG
ERROR: this dump creates ~$needed tables/indexes/sequences/constraints,
with its busiest single table alone needing ~$busiest_table_count of
those (a concurrent query against it during restore would lock that many
more, system-wide) — a combined ~$required, more than half of
max_locks_per_transaction ($mlpt) x (max_connections ($maxconn) +
max_prepared_transactions ($maxprep)) = $capacity lock-table slots.
Importing it in one transaction (required for restore atomicity — see
this script's own comment on -1 below) risks "out of shared memory" /
"You might need to increase max_locks_per_transaction", for this restore
or for the live app's own queries against the restored tables afterward.

Raise max_locks_per_transaction in compose.yaml (db service — see its own
comment there), then recreate the db container (bin/hs up -d db) and
retry. Refusing before the trial import; nothing has been touched.
MSG
    return 1
  fi
}

# ---- 3. ensure db is up (NOT the app) — shared by --drill and the real
# restore below, both of which need it for the check and the trial import
# that follow.
#
# `hs up -d db` is NOT side-effect-free on an already-running container:
# `docker compose up` recreates a service whose actual container config
# differs from compose.yaml's CURRENT desired state — exactly the state
# right after this very change is pulled but before its one-time manual
# apply step (docs/PLAYBOOK.md §6) has been done on a given host. Calling
# it unconditionally would make --drill (contract: "real DB/app untouched")
# recreate the live db container as a side effect of a routine/scheduled
# drill, with the same brief downtime for `hindsight`'s open connections
# that the manual apply step itself causes on purpose.
#
# So: only call `up -d db` when db is NOT already reachable at all (`hs
# exec -T db true` fails outright for a stopped/nonexistent container,
# cheaply and without starting anything) -- the genuine cold-restore case
# (fresh server, nothing ever started, or recovering after a crash with
# nothing up), for the real restore ONLY. --drill never calls it: if db
# is not reachable, it refuses with a clear message instead of starting
# (or recreating) it itself.
say "Ensuring db is up (hindsight itself is untouched for now)"
if ! "$HS" exec -T db true >/dev/null 2>&1; then
  if [ "$DRILL" = 1 ]; then
    echo "ERROR: db is not reachable — --drill never starts or recreates it itself (that could recreate a live container whose config has changed since it was last started). Start it first: bin/hs up -d db" >&2
    exit 1
  fi
  "$HS" up -d db
fi
for _ in $(seq 1 30); do
  "$HS" exec -T db pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1 && break
  sleep 1
done
"$HS" exec -T db pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1 \
  || { echo "ERROR: db did not become ready" >&2; exit 1; }

# ---- 4. lock-capacity preflight — before ANY trial import, drill or real -
say "Checking lock-table capacity against this dump's size"
check_lock_capacity "$TMP" || exit 1
echo "    ok"

if [ "$DRILL" = 1 ]; then
  # ---- drill: restore into a throwaway DB; real DB/app untouched ---------
  trial_import_and_check || exit 1

  if [ "$DRILL_FULL" = 1 ]; then
    say "Drill-full: booting a temporary hindsight against $TRIAL_DB"
    PORT="${HINDSIGHT_DRILL_PORT:-18888}"
    api_key="${HINDSIGHT_API_TENANT_API_KEY:-}"
    [ -n "$api_key" ] || { echo "ERROR: HINDSIGHT_API_TENANT_API_KEY not set — needed to query bank counts" >&2; exit 1; }

    # Header goes to curl via a `-K -` config file read from stdin, never
    # as a `-H` argv token — argv is visible to every local user via
    # `ps`/`/proc/<pid>/cmdline`, stdin is not. Backslash/quote are escaped
    # because curl's config-file parser treats a bare `"`/`\` in the value
    # as syntax (would both break parsing and — if a specially-crafted key
    # ever managed to inject a second `header =` line — forge an extra
    # header), not because an API key is expected to contain them.
    bank_total() {  # bank_total <base-url>
      local esc_key
      esc_key=$(printf '%s' "$api_key" | sed 's/\\/\\\\/g; s/"/\\"/g')
      printf 'header = "Authorization: Bearer %s"\n' "$esc_key" \
        | curl -fsS --max-time 5 -K - "$1/v1/default/banks?limit=1" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin)["total"])'
    }

    live_url="$("$HS" url)"
    live_total="$(bank_total "$live_url")" || { echo "ERROR: could not read bank count from the live instance ($live_url)" >&2; exit 1; }
    echo "    live bank count ($live_url): $live_total"

    # The drill DB's connection string (carries HINDSIGHT_DB_PASSWORD) is
    # exported as a real shell/process env var and referenced in `-e` by
    # NAME ONLY — `docker compose run -e NAME=value` would otherwise put
    # the password straight into this process's argv (visible via `ps`).
    export HINDSIGHT_API_DATABASE_URL="postgresql://${DB_USER}:${HINDSIGHT_DB_PASSWORD}@db:5432/${TRIAL_DB}"
    DRILL_CID="$(docker compose -f "$CONFIG_DIR/compose.yaml" \
      --env-file "$CONFIG_DIR/version.env" --env-file "$CONFIG_DIR/base.env" --env-file "$CONFIG_DIR/secrets.env" \
      run --rm -d --no-deps -p "127.0.0.1:${PORT}:8888" \
      -e HINDSIGHT_API_DATABASE_URL \
      hindsight)"
    unset HINDSIGHT_API_DATABASE_URL

    drill_url="http://127.0.0.1:${PORT}"
    echo "    waiting for $drill_url/health"
    ok=0
    for _ in $(seq 1 30); do
      curl -fsS --max-time 3 "$drill_url/health" >/dev/null 2>&1 && { ok=1; break; }
      sleep 2
    done
    [ "$ok" = 1 ] || { echo "ERROR: drill-full container never became healthy — see: docker logs $DRILL_CID" >&2; exit 1; }

    drill_total="$(bank_total "$drill_url")" || { echo "ERROR: could not read bank count from the drill container" >&2; exit 1; }
    echo "    drill bank count ($drill_url): $drill_total"

    if [ "$drill_total" != "$live_total" ]; then
      echo "ERROR: bank count mismatch — live=$live_total drill=$drill_total" >&2
      echo "        (expected if banks were created after this dump was taken — re-run against a newer snapshot to confirm)" >&2
      exit 1
    fi
    echo "    bank counts match ($live_total)"
  fi

  exit 0
fi

# ---- 5. mandatory trial import — before ANYTHING destructive --------------
# A gzip-valid, structurally-plausible dump can still be invalid SQL (or SQL
# that imports but is missing core tables) — the only way to know for sure
# is to actually import it. This runs the exact same check --drill does,
# into its own throwaway database, and the live database/app are not
# touched by any of the steps below (stop, backup, DROP DATABASE, restore)
# unless this succeeds.
if ! trial_import_and_check; then
  echo "ERROR: trial import failed — the live database and hindsight are untouched." >&2
  exit 1
fi
echo "Trial import OK — the live database and hindsight are still untouched; proceeding with the real restore."
# A failed drop here must ABORT, not just warn-and-continue: proceeding
# anyway would still be safe for the live database (nothing destructive
# has happened to it yet either way), but silently continuing past an
# unexplained dropdb failure is itself a bad sign about the db container
# worth stopping for, and TRIAL_CREATED stays 1 (not cleared below) so the
# EXIT trap's own cleanup still gets a second attempt at dropping it
# instead of this throwaway database being quietly orphaned.
if ! "$HS" exec -T db dropdb -U "$DB_USER" --if-exists "$TRIAL_DB"; then
  echo "ERROR: could not drop trial database $TRIAL_DB after a successful trial import — aborting before touching the live database or app." >&2
  echo "       Investigate, then drop it manually: hs exec -T db dropdb -U $DB_USER $TRIAL_DB" >&2
  exit 1
fi
TRIAL_CREATED=0

# ---- 6. confirm -------------------------------------------------------------
echo
echo "About to REPLACE database '$DB_NAME' from: ${R2_KEY:-$LOCAL_PATH}"
if [ "$YES" != 1 ]; then
  ask "Continue?" || { echo "aborted (nothing changed)."; exit 1; }
fi

# ---- 7. stop hindsight and verify it's actually stopped --------------------
# Stopped BEFORE the backup below, not after: backing up first would leave
# a window where a write lands after the dump but before the app actually
# stops — gone for good the moment the next step drops the database, and
# not in the "pre-restore" dump either. Stopping first makes that dump
# provably the exact final state, matching the same ordering bin/upgrade.sh
# uses for its own pre-upgrade backup.
say "Stopping hindsight"
"$HS" stop hindsight
running_services="$("$HS" ps --services --status running)"
if printf '%s\n' "$running_services" | grep -qx hindsight; then
  echo "ERROR: hindsight is still running after 'hs stop hindsight'" >&2
  exit 1
fi

# ---- 8. local backup — must succeed, or the whole script aborts here ------
say "Local backup (pre-restore) — required before touching anything"
backup_out="$("$CONFIG_DIR/bin/backup.sh" pre-restore)"
echo "$backup_out"
PRE_RESTORE_DUMP="$(env_get <(printf '%s\n' "$backup_out") BACKUP_PREFIX)-db.sql.gz"

# ---- 9. recreate the database -----------------------------------------------
say "Recreating database $DB_NAME"
"$HS" exec -T db psql -v ON_ERROR_STOP=1 -U "$DB_USER" -d postgres \
  -c "DROP DATABASE IF EXISTS $DB_NAME WITH (FORCE);" \
  -c "CREATE DATABASE $DB_NAME OWNER $DB_USER;"

# ---- 10. restore --------------------------------------------------------------
# Already proven to import cleanly by the trial above — this should not
# fail, but the same careful handling (single transaction, no silent
# partial state) applies regardless.
# -1/--single-transaction only takes effect alongside -f (or -c) — hence
# `-f -` to read the script from stdin instead of relying on plain
# redirection, so a failure partway through rolls the whole restore back.
say "Restoring"
if gunzip -c "$TMP" | "$HS" exec -T db psql -v ON_ERROR_STOP=1 -1 -f - -U "$DB_USER" -d "$DB_NAME"; then
  rm -f "$TMP"
  if [ "$NO_START" = 1 ]; then
    echo "Restore OK. --no-start given: leaving hindsight stopped."
  else
    say "Starting hindsight"
    # `up -d` (create-if-missing + start), not `start` (which can only start
    # a container that already exists) — a truly cold restore (step 3
    # above) can run against a stack where hindsight's container was never
    # created at all, e.g. after `hs down` or on a fresh server; `start`
    # would silently do nothing in that case and `hs ready` would then
    # time out against nothing listening. `up -d` is a no-op either way
    # when the container already exists and is already running.
    "$HS" up -d hindsight
    "$HS" ready
  fi
else
  rm -f "$TMP"
  cat >&2 <<TXT

ERROR: restore failed — hindsight NOT restarted. The database is in a
partial/unknown state (the DROP DATABASE above already ran). This should
not happen given the trial import above already proved this exact dump
imports cleanly — investigate the db container itself (disk space, etc.)
before retrying.

To retry, restore again from the pre-restore backup this run just made:
  bin/restore-db.sh $([ "$NO_START" = 1 ] && printf -- '--no-start ')$PRE_RESTORE_DUMP
TXT
  exit 1
fi
