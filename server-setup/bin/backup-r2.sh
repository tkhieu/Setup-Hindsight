#!/usr/bin/env bash
# Backup to Cloudflare R2. Called by the hindsight-backup@<mode> systemd
# service (see ../systemd/).
#
#   backup-r2.sh 6h        dump DB -> db/6h/       (every 6h)
#   backup-r2.sh daily     promote newest 6h -> db/daily/
#   backup-r2.sh weekly    promote -> db/weekly/
#   backup-r2.sh monthly   promote -> db/monthly/
#
# This script NEVER deletes. Expiry is R2's job (lifecycle rules), so even a
# compromised server can't erase backup history.
#
# daily/weekly/monthly use `rclone copyto` between two prefixes in the same
# bucket — a server-side operation (no bytes re-downloaded) that also
# guarantees the daily/weekly/monthly copy is a real, consistent snapshot
# rather than a separate dump taken at a slightly different time.
set -euo pipefail

CONFIG_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
cd "$CONFIG_DIR"
HS="$CONFIG_DIR/bin/hs"
# shellcheck disable=SC1091
. "$CONFIG_DIR/bin/lib/dump.sh"
# shellcheck disable=SC1091
. "$CONFIG_DIR/bin/lib/lock.sh"
acquire_ops_lock "$CONFIG_DIR"
MODE="${1:?usage: backup-r2.sh 6h|daily|weekly|monthly}"

set -a
# shellcheck disable=SC1091
. ./base.env
# shellcheck disable=SC1091
[ -f ./secrets.env ] && . ./secrets.env
set +a

DB_USER="${HINDSIGHT_DB_USER:-hindsight_user}"
DB_NAME="${HINDSIGHT_DB_NAME:-hindsight_db}"

RCLONE="${RCLONE_BIN:-$HOME/.local/bin/rclone}"
[ -x "$RCLONE" ] || { echo "rclone not found at $RCLONE — run bin/install-systemd.sh" >&2; exit 1; }

for v in R2_BUCKET RCLONE_CONFIG_R2_ENDPOINT RCLONE_CONFIG_R2_ACCESS_KEY_ID RCLONE_CONFIG_R2_SECRET_ACCESS_KEY; do
  [ -n "${!v:-}" ] || { echo "missing required var: $v (see secrets.env.example)" >&2; exit 1; }
done
DEST="r2:$R2_BUCKET"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"

log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# Newest object directly under a prefix (ISO stamp filenames sort correctly).
newest() { "$RCLONE" lsf "$DEST/$1" --files-only --include '*.sql.gz' 2>/dev/null | sort | tail -1; }

# A snapshot timestamp this far in the future (clock skew between this
# host and whatever wrote the snapshot) is tolerated as "fresh"; any
# further in the future than this is refused outright rather than silently
# treated as fresh (a negative age would otherwise always pass the "is it
# stale" check below, no matter how far in the future).
CLOCK_SKEW_ALLOWANCE_SECONDS=300

# Documented upper bound for HINDSIGHT_BACKUP_STALE_HOURS: 1 year. Nothing
# about "how stale is too stale for the 6h tier" is meaningfully different
# past a few days, let alone a year, so this is a sanity cap, not a tuning
# knob anyone should need to raise. It also keeps the validation below
# from ever doing arithmetic on a pathologically long digit string: digit
# COUNT is checked against this value's own digit count first, before
# $((...)) ever runs, so an absurd input like 2562047788015216 (16 digits
# -- confirmed to make a genuinely fresh snapshot read as stale once
# multiplied by 3600, due to silently wrapping bash's 64-bit signed
# arithmetic) or 18446744073709551617 (confirmed to be ACCEPTED outright,
# for the same reason) is rejected by its length alone, never evaluated.
STALE_LIMIT_MAX_HOURS=8760

promote() {  # promote <dest-prefix>
  local dst="$1" src stamp iso snap_epoch now_epoch age_seconds \
    stale_limit_hours stale_limit_trimmed stale_limit_seconds age_h age_m
  src="$(newest db/6h)"
  [ -n "$src" ] || { echo "no 6h snapshot to promote yet" >&2; exit 1; }
  log "promote db/6h/$src -> db/$dst/$src  (server-side)"
  "$RCLONE" copyto "$DEST/db/6h/$src" "$DEST/db/$dst/$src"
  log "done"

  # Read/validated HERE, not at the top level of the script, so an invalid
  # HINDSIGHT_BACKUP_STALE_HOURS can never affect `6h` mode, which never
  # calls promote() and never uses this var at all. `-` (not `:-`) so an
  # explicitly empty HINDSIGHT_BACKUP_STALE_HOURS="" is rejected as
  # invalid rather than silently falling back to the default — only an
  # UNSET var gets the default.
  stale_limit_hours="${HINDSIGHT_BACKUP_STALE_HOURS-18}"
  case "$stale_limit_hours" in
    ''|*[!0-9]*)
      echo "invalid HINDSIGHT_BACKUP_STALE_HOURS: '$stale_limit_hours' (must be a positive integer, in hours, from 1 to $STALE_LIMIT_MAX_HOURS)" >&2
      exit 1 ;;
  esac
  # Strip leading zeros (e.g. "08" -> "8") into a SEPARATE variable, purely
  # to size- and range-check it -- stale_limit_hours itself (with any
  # leading zeros intact) is still what gets shown in the error message
  # below. Done by string manipulation, not `$(( ))`: a digit string can
  # be arbitrarily long here (two real inputs that made it this far before
  # this fix: 2562047788015216 and 18446744073709551617), and evaluating
  # one of those in arithmetic context is exactly what silently wrapped
  # bash's 64-bit signed arithmetic and let a huge/invalid "limit" through.
  stale_limit_trimmed="$stale_limit_hours"
  while [ "${#stale_limit_trimmed}" -gt 1 ]; do
    case "$stale_limit_trimmed" in
      0*) stale_limit_trimmed="${stale_limit_trimmed#0}" ;;
      *) break ;;
    esac
  done
  # Digit-COUNT comparison first (and short-circuits before any arithmetic
  # runs at all when it fails) -- only once the trimmed string is known to
  # have no more digits than STALE_LIMIT_MAX_HOURS itself is it safe to
  # evaluate it with $(( )).
  if [ "${#stale_limit_trimmed}" -gt "${#STALE_LIMIT_MAX_HOURS}" ] \
       || [ "$((10#$stale_limit_trimmed))" -lt 1 ] \
       || [ "$((10#$stale_limit_trimmed))" -gt "$STALE_LIMIT_MAX_HOURS" ]; then
    echo "invalid HINDSIGHT_BACKUP_STALE_HOURS: '$stale_limit_hours' (must be a positive integer, in hours, from 1 to $STALE_LIMIT_MAX_HOURS)" >&2
    exit 1
  fi
  stale_limit_seconds=$(( 10#$stale_limit_trimmed * 3600 ))

  # Copy happens UNCONDITIONALLY above, even for a stale snapshot — so the
  # last good 6h snapshot is never lost to the 6h tier's own 7-day R2
  # lifecycle expiry just because the 6h cadence itself broke. The failure
  # below only ever follows a successful copy; it exists purely so
  # OnFailure (systemd unit, see systemd/hindsight-backup@.service) fires
  # and someone notices the 6h tier is broken, instead of daily/weekly/
  # monthly silently "succeeding" on the same stale snapshot forever (the
  # exact outage this masked from 2026-12-20 to 2026-12-27/28).
  stamp="${src%.sql.gz}"
  if [[ "$stamp" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]]; then
    iso="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}T${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}Z"
    snap_epoch="$(date -u -d "$iso" +%s 2>/dev/null)" && [ -n "$snap_epoch" ] \
      || { echo "ERROR: could not parse snapshot timestamp '$stamp' from $src" >&2; exit 1; }
  else
    echo "ERROR: snapshot filename '$src' does not have the expected UTC-stamp format (YYYYMMDDTHHMMSSZ) — cannot check its age" >&2
    exit 1
  fi
  now_epoch="$(date -u +%s)"
  # Compared in SECONDS throughout, never hours: dividing age by 3600
  # before comparing would truncate (an 18h30m-old snapshot would read as
  # "18h", passing an 18h limit it should fail).
  age_seconds=$(( now_epoch - snap_epoch ))
  if [ "$age_seconds" -lt "$(( -CLOCK_SKEW_ALLOWANCE_SECONDS ))" ]; then
    echo "ERROR: snapshot $src has a timestamp $(( -age_seconds ))s in the future (beyond the ${CLOCK_SKEW_ALLOWANCE_SECONDS}s clock-skew allowance) — refusing to treat it as fresh; check clock sync on this host and whatever wrote $src." >&2
    exit 1
  fi
  [ "$age_seconds" -ge 0 ] || age_seconds=0
  if [ "$age_seconds" -gt "$stale_limit_seconds" ]; then
    age_h=$(( age_seconds / 3600 ))
    age_m=$(( (age_seconds % 3600) / 60 ))
    echo "ERROR: promoted db/6h/$src to db/$dst/, but it is ${age_h}h${age_m}m old (limit: ${stale_limit_hours}h, set via HINDSIGHT_BACKUP_STALE_HOURS) — the 6h tier looks broken, investigate why 6h backups stopped." >&2
    exit 1
  fi
}

case "$MODE" in
  6h)
    # Dump to a LOCAL temp file first and validate it structurally (same
    # check as bin/backup.sh — gzip -t plus the pg_dump completion footer,
    # not a byte-size floor: a freshly-initialized, schema-less database
    # produces a genuinely tiny but complete dump) BEFORE any network
    # upload — not after, via a staging/ prefix and a round-trip read-back
    # of its size. On any failure, nothing is uploaded at all: no object of
    # any kind, in any prefix, not even transiently.
    # Traps installed FIRST, before anything that touches the filesystem —
    # $tmp initialised to "" so on_dump_exit is safe under `set -u` even if
    # a signal lands before mktemp ever runs. EXIT handles normal
    # success/failure exits. TERM/INT/HUP are trapped explicitly (not left
    # to bash's untrapped-signal default) so cleanup is guaranteed
    # regardless of shell/version quirks, and — critically — so execution
    # never resumes past the interruption point: each signal handler
    # removes $tmp and exits immediately itself, instead of merely running
    # a cleanup command and falling back into the script body (which could
    # then try to upload a $tmp that cleanup just deleted). SIGKILL can't
    # be trapped at all, nor can a signal land in the instant between
    # mktemp creating the file and `tmp=` capturing its name — that last
    # sliver is what sweep_stale_dump_tmp below is for, on the NEXT run.
    tmp=""
    # `[ -z ] ||` (not `[ -n ] &&`): when $tmp is still empty this must
    # still return 0 -- called as a bare statement under `set -e` (both as
    # the EXIT trap and directly from on_dump_signal below), a `&&` form
    # would itself abort via set -e the moment $tmp is empty, well before
    # the signal handler gets to print its own message or exit code.
    on_dump_exit() { [ -z "$tmp" ] || rm -f "$tmp" || true; }
    trap on_dump_exit EXIT
    on_dump_signal() {  # on_dump_signal <TERM|INT|HUP>
      local sig="$1" code
      trap - EXIT INT TERM HUP
      case "$sig" in
        TERM) code=143 ;;
        INT) code=130 ;;
        *) code=129 ;;
      esac
      on_dump_exit
      echo "ERROR: backup-r2.sh 6h interrupted by SIG$sig — temp dump removed, nothing uploaded." >&2
      exit "$code"
    }
    trap 'on_dump_signal TERM' TERM
    trap 'on_dump_signal INT' INT
    trap 'on_dump_signal HUP' HUP

    DUMP_DIR="$(dump_tmp_dir "$CONFIG_DIR")" || exit 1
    DUMP_TMP_NAME_PREFIX="$(dump_tmp_name_prefix "$CONFIG_DIR")" || exit 1
    sweep_stale_dump_tmp "$DUMP_DIR" "$DUMP_TMP_NAME_PREFIX"
    tmp="$(mktemp "$(dump_tmp_mktemp_template "$DUMP_DIR" "$DUMP_TMP_NAME_PREFIX")")"
    chmod 600 "$tmp"

    final="db/6h/$STAMP.sql.gz"
    log "dump -> $tmp (local)"
    if ! "$HS" exec -T db pg_dump -U "$DB_USER" "$DB_NAME" | gzip > "$tmp"; then
      echo "ERROR: pg_dump failed — nothing uploaded." >&2
      exit 1
    fi

    assert_valid_pg_dump "$tmp" \
      || { echo "ERROR: dump is corrupt or truncated (missing the pg_dump completion footer) — nothing uploaded." >&2; exit 1; }

    log "upload $tmp -> $final ($(stat -c%s "$tmp") bytes)"
    "$RCLONE" copyto "$tmp" "$DEST/$final"
    log "done"
    ;;

  daily)   promote daily   ;;
  weekly)  promote weekly  ;;
  monthly) promote monthly ;;

  *) echo "invalid mode: $MODE" >&2; exit 1 ;;
esac
