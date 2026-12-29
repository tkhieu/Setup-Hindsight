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
# --lock-capacity-warn-only  turn the lock-table-capacity preflight's
#               refusal into a warning (still printed) that does not abort
#               the restore -- see check_lock_capacity's own comment on
#               when this is appropriate (bin/upgrade.sh's automatic
#               rollback) and when it is not (everything else).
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
# shellcheck disable=SC1091
. "$CONFIG_DIR/bin/lib/lock_capacity.sh"
HS="$CONFIG_DIR/bin/hs"

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ask() { read -r -p "$1 [y/N] " a; [ "$a" = y ] || [ "$a" = Y ]; }

YES=0
NO_START=0
DRILL=0
DRILL_FULL=0
LOCK_CAPACITY_WARN_ONLY=0
SOURCE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=1 ;;
    --no-start) NO_START=1 ;;
    --lock-capacity-warn-only) LOCK_CAPACITY_WARN_ONLY=1 ;;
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
RCLONE_PID=""
# shellcheck disable=SC2329  # invoked by the EXIT trap (and the signal traps below)
do_cleanup_restore() {  # do_cleanup_restore <incoming-status> -- returns the (possibly escalated) status
  local status="$1" f
  # If a signal landed while rclone was still running (RCLONE_PID set --
  # the fetch step below backgrounds it and `wait`s, clearing this back to
  # "" only once that wait returns normally), terminate it and WAIT for it
  # to actually exit before touching its .partial file below. Without this
  # explicit wait, rclone could still be mid-write (or could write a FRESH
  # .partial after a stale one is removed) the instant this function's own
  # `rm` runs, racing it -- a partial that is written again after cleanup
  # already ran would never be cleaned up at all. `kill`/`wait` on an
  # already-exited PID both fail harmlessly (`|| true`): rclone finishing
  # and being reaped by the fetch step's own `wait` an instant before a
  # signal arrives is not an error here, just nothing left to do.
  if [ -n "$RCLONE_PID" ]; then
    kill -TERM "$RCLONE_PID" 2>/dev/null || true
    wait "$RCLONE_PID" 2>/dev/null || true
    RCLONE_PID=""
  fi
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
  # glob, so word-splitting never touches $TMP's own value. Applies the
  # SAME not-a-symlink/regular-file/owned-by-us checks sweep_stale_dump_tmp
  # uses (lib/dump.sh's safe_rm_dump_file), not a bare `rm -f`.
  if [ -n "$TMP" ]; then
    for f in "$TMP".*.partial; do
      safe_rm_dump_file "$f"
    done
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
  #
  # Backgrounded (`&`) and explicitly `wait`ed on, rather than run as a
  # plain foreground command, so RCLONE_PID is a real, known PID the whole
  # time this is running -- do_cleanup_restore's own `kill`+`wait` on it
  # (see its comment) is what guarantees rclone has actually exited BEFORE
  # cleanup ever removes its .partial file, if a signal arrives while this
  # is still in flight. Reset to "" right after this wait returns normally
  # so that later cleanup (now or on a clean exit) has nothing left to
  # kill or wait for. `exec` replaces the subshell with rclone itself, so
  # $! is guaranteed to be rclone's own PID, not a wrapper shell's -- it
  # already worked without this because bash optimises away the subshell
  # for a single trailing command, but that is an implementation detail,
  # not a guarantee.
  ( umask 077; exec "$RCLONE" copyto "r2:$R2_BUCKET/$R2_KEY" "$TMP" ) &
  RCLONE_PID=$!
  rclone_rc=0
  wait "$RCLONE_PID" || rclone_rc=$?
  RCLONE_PID=""
  [ "$rclone_rc" -eq 0 ] || { echo "ERROR: rclone fetch failed (exit $rclone_rc)" >&2; exit 1; }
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
# that config failed with "out of shared memory". A live session WAS
# observed holding ~2900 locks at once around that time, because
# Postgres's planner takes an AccessShareLock on EVERY index of a table it
# plans a query against, not just the one it picks -- so any session
# touching the dump's busiest table (here, the ~2900-index memory_units)
# adds roughly that many MORE locks, system-wide, on top of whatever the
# restore's own transaction is holding.
#
# Concurrency reproduces the exact same error (see below) and is the most
# likely explanation for the incident -- but how many concurrent sessions
# were actually touching memory_units at the moment the real restore
# failed was NOT recorded, and the reproduction below needed TEN, not
# one, to trip the identical known-failing config. The busiest table's own
# index count is still added only ONCE (one concurrent session's worth),
# not multiplied by ten: that one addition is already enough to push
# $required past half of capacity for the known-failing (3065, 64, 100, 0)
# case (see check_lock_capacity below) -- it is a conservative heuristic
# CALIBRATED to refuse that known-bad input, not a claim that exactly one
# concurrent session is the established mechanism of the 2026-12-29
# incident, or that one session is always "enough" in general.
#
# Measured with no concurrency modelled (scratch pgvector/pgvector:pg18,
# max_locks_per_transaction 64, max_connections 100, one transaction,
# 2026-12-30): the highest count that PASSED and the lowest that FAILED,
# both confirmed repeatable --
#   - 7356 cheap objects (empty CREATE TABLE statements) pass; 7357 fail.
#   - 14708 real partial HNSW indexes on ONE tiny table pass; 14709 fail
#     (these two object types do NOT cost the same number of lock slots --
#     roughly double for real indexes -- and that gap's exact cause is not
#     verified, so it is not explained further here).
# At max_locks_per_transaction 1024 (same max_connections 100): 109382
# cheap objects pass; 109383 fail.
#
# The concurrency mechanism this check models WAS reproduced directly:
# with a real ~2900-index table and K concurrent sessions each holding
# one open transaction against it (query planned, never committed) while
# a separate single transaction creates 3000 real partial HNSW indexes on
# another table -- at max_locks_per_transaction=64, K=9 succeeds, K=10
# fails with the exact error above (reproduced twice); at 1024, the same
# scenario still succeeds up to K=95 (near this scratch container's own
# max_connections=100 ceiling -- no failure boundary was found within
# what that many real connections can even test, so 1024's own failure
# point under this exact scenario is NOT known, only that it is higher
# than can be exercised here). See docs/PLAYBOOK.md §6 "Lock-table
# capacity" for the full numbers and reproduction details.
check_lock_capacity() {  # check_lock_capacity <dump-file>
  local dump="$1" counts needed busiest_table_count assess capacity required mlpt maxconn maxprep margin_divisor=2
  # Both counts come from ONE streaming pass over the dump (lib/dump.sh's
  # count_dump_lock_objects) -- see its own comment for why a naive
  # line-anchored grep/sed pair (the previous version of this check) both
  # under- and over-counts: it has no notion of COPY data (a text row that
  # happens to start with "CREATE INDEX " or "CREATE TABLE " was counted
  # as DDL -- reachable, since Hindsight stores free text), and its
  # table-name regex assumed an index name has no embedded space and ends
  # at the first one (false for a quoted name that does, and for
  # `ON ONLY <table>`, which it read as table name "ONLY").
  #
  # count_dump_lock_objects itself fails loudly (non-zero return, nothing
  # printed to stdout) on a decompression/parse failure, never silently as
  # "0 0, looks fine" -- so this must NOT default to 0 on failure here.
  if ! counts="$(count_dump_lock_objects "$dump")"; then
    return 1
  fi
  needed="$(printf '%s\n' "$counts" | sed -n '1p')"
  busiest_table_count="$(printf '%s\n' "$counts" | sed -n '2p')"
  case "$needed" in '' | *[!0-9]*) echo "ERROR: lock-table object count parsing returned a non-numeric NEEDED value ('$needed') for '$dump'" >&2; return 1 ;; esac
  case "$busiest_table_count" in '' | *[!0-9]*) echo "ERROR: lock-table object count parsing returned a non-numeric BUSIEST value ('$busiest_table_count') for '$dump'" >&2; return 1 ;; esac
  # A dump creating literally nothing new (e.g. a genuinely fresh,
  # schema-less install — HINDSIGHT_DRILL_MIN_ROWS=0's own use case)
  # cannot exhaust the lock table on its own no matter how small the
  # current setting is: skip querying it at all, rather than refuse (or
  # need a reachable db with these exact GUCs) for a dump this trivial.
  [ "$needed" -gt 0 ] || return 0

  # lib/lock_capacity.sh's lock_capacity_assess does the actual GUC-reading
  # and arithmetic (shared with bin/upgrade.sh's own pre-flight check,
  # which needs the exact same formula against the LIVE catalog instead of
  # a dump — see its own comment on why). $required is $needed PLUS the
  # busiest single table's own index count once — see this function's own
  # leading comment for what that term models and does NOT claim.
  assess="$(lock_capacity_assess "$HS" "$DB_USER" "$needed" "$busiest_table_count")" || return 1
  read -r capacity required mlpt maxconn maxprep <<EOF
$assess
EOF

  # Only half of the nominal capacity is budgeted to this required total:
  # the other half is headroom for whatever ELSE is already holding locks
  # on this server beyond the one concurrent session already modelled
  # above. This is deliberately the plain, documented
  # max_locks_per_transaction x (max_connections + max_prepared_transactions)
  # formula, not the larger figure this change's own measurement found
  # Postgres will actually tolerate in practice (compose.yaml) — the gap
  # between the two IS the margin, not a reason to shrink it further.
  if [ "$required" -gt "$(( capacity / margin_divisor ))" ]; then
    # LOCK_CAPACITY_WARN_ONLY (--lock-capacity-warn-only): this estimate
    # becomes a warning instead of a refusal. Exists for exactly one
    # caller — bin/upgrade.sh's automatic rollback, restoring the EXACT
    # pre-upgrade dump with hindsight already stopped, where refusing here
    # would leave hindsight down over an ESTIMATE instead of trying the
    # restore — the mandatory trial import, in its own single transaction
    # right after this, still protects the data either way: it fails
    # cleanly, touching nothing real, if the estimate turns out to be
    # right. A normal --drill or real restore never sets this; it keeps
    # refusing before the trial import, same as always.
    if [ "${LOCK_CAPACITY_WARN_ONLY:-0}" = 1 ]; then
      cat >&2 <<MSG
WARNING: this dump creates ~$needed tables/indexes/sequences/constraints,
with its busiest single table alone needing ~$busiest_table_count of
those (a concurrent query against it during restore would lock that many
more, system-wide) — a combined ~$required, more than half of
max_locks_per_transaction ($mlpt) x (max_connections ($maxconn) +
max_prepared_transactions ($maxprep)) = $capacity lock-table slots.
Continuing anyway (--lock-capacity-warn-only): the mandatory trial
import, in its own single transaction, still protects the data.
MSG
      return 0
    fi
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
retry. Refusing before the trial import; nothing has been touched. If
this is an automatic or manual rollback and hindsight is already stopped,
--lock-capacity-warn-only continues anyway instead of refusing (see
docs/PLAYBOOK.md's rollback section).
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
