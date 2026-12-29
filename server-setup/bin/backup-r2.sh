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

# Overridable: tolerates exactly one missed 6h run (~12h gap between the
# two snapshots either side of it) but not a day-long outage. Deliberately
# a single flat default rather than per-tier: daily/weekly/monthly all
# promote from the SAME newest db/6h snapshot, so they'd all go stale (or
# not) together anyway.
STALE_LIMIT_HOURS="${HINDSIGHT_BACKUP_STALE_HOURS:-18}"
[[ "$STALE_LIMIT_HOURS" =~ ^[0-9]+$ ]] && [ "$STALE_LIMIT_HOURS" -gt 0 ] \
  || { echo "invalid HINDSIGHT_BACKUP_STALE_HOURS: '$STALE_LIMIT_HOURS' (must be a positive integer, in hours)" >&2; exit 1; }

promote() {  # promote <dest-prefix>
  local dst="$1" src stamp iso snap_epoch now_epoch age_hours
  src="$(newest db/6h)"
  [ -n "$src" ] || { echo "no 6h snapshot to promote yet" >&2; exit 1; }
  log "promote db/6h/$src -> db/$dst/$src  (server-side)"
  "$RCLONE" copyto "$DEST/db/6h/$src" "$DEST/db/$dst/$src"
  log "done"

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
  age_hours=$(( (now_epoch - snap_epoch) / 3600 ))
  if [ "$age_hours" -gt "$STALE_LIMIT_HOURS" ]; then
    echo "ERROR: promoted db/6h/$src to db/$dst/, but it is ${age_hours}h old (limit: ${STALE_LIMIT_HOURS}h, set via HINDSIGHT_BACKUP_STALE_HOURS) — the 6h tier looks broken, investigate why 6h backups stopped." >&2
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
    DUMP_DIR="$(dump_tmp_dir "$CONFIG_DIR")" || exit 1
    sweep_stale_dump_tmp "$DUMP_DIR"
    tmp="$(mktemp "$DUMP_DIR/$DUMP_TMP_PREFIX.XXXXXX.sql.gz")"
    chmod 600 "$tmp"

    # EXIT handles normal success/failure exits. TERM/INT/HUP are trapped
    # explicitly (not left to bash's untrapped-signal default) so cleanup
    # is guaranteed regardless of shell/version quirks, and — critically —
    # so execution never resumes past the interruption point: each signal
    # handler removes $tmp and exits immediately itself, instead of merely
    # running a cleanup command and falling back into the script body
    # (which could then try to upload a $tmp that cleanup just deleted).
    # SIGKILL can't be trapped at all; sweep_stale_dump_tmp above is what
    # catches that case, on the NEXT run.
    on_dump_exit() { rm -f "$tmp"; }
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
