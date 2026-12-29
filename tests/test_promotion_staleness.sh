#!/bin/sh
# bin/backup-r2.sh daily/weekly/monthly must still promote (copy) the
# newest db/6h snapshot even when it is stale -- the last good snapshot
# must not be lost just because the 6h tier itself broke -- but then exit
# non-zero with a clear message naming the snapshot, its age and the
# limit, so the unit's OnFailure notification fires. A fresh snapshot
# behaves exactly as before (exit 0). An unparseable stamp, or an invalid
# HINDSIGHT_BACKUP_STALE_HOURS, must also fail loudly.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin/lib"
cp "$SS/bin/backup-r2.sh" "$TMP/bin/backup-r2.sh"
cp "$SS/bin/lib/dump.sh" "$TMP/bin/lib/dump.sh"
cp "$SS/bin/lib/lock.sh" "$TMP/bin/lib/lock.sh"
chmod +x "$TMP/bin/backup-r2.sh"

cat > "$TMP/bin/hs" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$TMP/bin/hs"

cat > "$TMP/base.env" <<'EOF'
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=hindsight_db
R2_BUCKET=test-bucket
RCLONE_CONFIG=/dev/null
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
EOF
cat > "$TMP/secrets.env" <<'EOF'
RCLONE_CONFIG_R2_ENDPOINT=http://fake.local
RCLONE_CONFIG_R2_ACCESS_KEY_ID=x
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=y
EOF

# fake-rclone's `lsf` answer is driven by $LSF_STAMP so each scenario below
# can point "newest db/6h" at a different snapshot.
RCLONE_LOG="$TMP/rclone.log"
cat > "$TMP/fake-rclone" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$RCLONE_LOG"
cmd="\$1"; shift
case "\$cmd" in
  lsf) echo "\${LSF_STAMP}.sql.gz"; exit 0 ;;
  copyto) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/fake-rclone"
export RCLONE_BIN="$TMP/fake-rclone"
cd "$TMP"

# ============================================================================
# 1. Fresh snapshot (just now): daily promotion succeeds exactly as before.
# ============================================================================
: > "$RCLONE_LOG"
export LSF_STAMP
LSF_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
if ! out="$(./bin/backup-r2.sh daily </dev/null 2>&1)"; then
  echo "FAIL: fresh snapshot should promote cleanly, got:"; echo "$out"; exit 1
fi
grep -q "copyto .*db/6h/.*db/daily/" "$RCLONE_LOG" \
  || { echo "FAIL: fresh-snapshot daily did not promote:"; cat "$RCLONE_LOG"; exit 1; }

# ============================================================================
# 2. Stale snapshot (10 days old, well past the 18h default): weekly must
#    STILL copy it (so it isn't lost), but exit non-zero naming the
#    snapshot, its age and the limit.
# ============================================================================
: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '10 days ago' +%Y%m%dT%H%M%SZ)"
set +e
out="$(./bin/backup-r2.sh weekly </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: a stale snapshot must make weekly promotion fail (exit non-zero), got exit 0:"; echo "$out"; exit 1; }
grep -q "copyto .*db/6h/.*db/weekly/" "$RCLONE_LOG" \
  || { echo "FAIL: stale snapshot was not still copied before failing:"; cat "$RCLONE_LOG"; exit 1; }
printf '%s' "$out" | grep -q "$LSF_STAMP" \
  || { echo "FAIL: error message does not name the stale snapshot:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -qE '[0-9]+h[0-9]+m old' \
  || { echo "FAIL: error message does not state the snapshot's age:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -q "limit: 18h" \
  || { echo "FAIL: error message does not state the configured limit:"; echo "$out"; exit 1; }

# ============================================================================
# 3. A snapshot just one missed 6h run old (~10h) must NOT be treated as
#    stale under the default limit.
# ============================================================================
: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '10 hours ago' +%Y%m%dT%H%M%SZ)"
if ! out="$(./bin/backup-r2.sh monthly </dev/null 2>&1)"; then
  echo "FAIL: a 10h-old snapshot (one missed 6h run) must not be treated as stale, got:"; echo "$out"; exit 1
fi

# ============================================================================
# 4. HINDSIGHT_BACKUP_STALE_HOURS is honoured (override makes a 10h-old
#    snapshot fail under a tighter limit).
# ============================================================================
: > "$RCLONE_LOG"
set +e
out="$(HINDSIGHT_BACKUP_STALE_HOURS=5 ./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: HINDSIGHT_BACKUP_STALE_HOURS=5 should make a 10h-old snapshot stale, got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -q "limit: 5h" \
  || { echo "FAIL: override limit not reflected in the error message:"; echo "$out"; exit 1; }

# ============================================================================
# 5. An unparseable stamp must fail loudly, not silently promote as fresh.
# ============================================================================
: > "$RCLONE_LOG"
LSF_STAMP="not-a-timestamp"
set +e
out="$(./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: an unparseable stamp must fail, got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -qi "does not have the expected" \
  || { echo "FAIL: expected a clear 'unparseable stamp' message, got:"; echo "$out"; exit 1; }

# ============================================================================
# 6. An invalid HINDSIGHT_BACKUP_STALE_HOURS must also fail loudly.
# ============================================================================
LSF_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
set +e
out="$(HINDSIGHT_BACKUP_STALE_HOURS=notanumber ./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: an invalid HINDSIGHT_BACKUP_STALE_HOURS must fail, got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -qi "invalid HINDSIGHT_BACKUP_STALE_HOURS" \
  || { echo "FAIL: expected a clear invalid-limit message, got:"; echo "$out"; exit 1; }

# ============================================================================
# 7. Exact age boundary under the default 18h limit: compared in SECONDS,
#    not truncated hours -- 17h59m must pass, 18h01m must fail (an integer
#    division of age/3600 would wrongly read both as "17h"/"18h" and let
#    an 18h30m-old snapshot slip through as if it were exactly 18h).
# ============================================================================
: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '-17 hours -59 minutes' +%Y%m%dT%H%M%SZ)"
if ! out="$(./bin/backup-r2.sh daily </dev/null 2>&1)"; then
  echo "FAIL: a 17h59m-old snapshot must NOT be treated as stale under an 18h limit, got:"; echo "$out"; exit 1
fi

: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '-18 hours -1 minutes' +%Y%m%dT%H%M%SZ)"
set +e
out="$(./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: an 18h01m-old snapshot must be treated as stale under an 18h limit, got exit 0:"; echo "$out"; exit 1; }

# ============================================================================
# 8. HINDSIGHT_BACKUP_STALE_HOURS explicitly set to an empty string must
#    fail as invalid, not silently fall back to the default 18h (only an
#    UNSET var gets the default).
# ============================================================================
LSF_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
set +e
out="$(HINDSIGHT_BACKUP_STALE_HOURS='' ./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: HINDSIGHT_BACKUP_STALE_HOURS='' must be rejected as invalid, got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -qi "invalid HINDSIGHT_BACKUP_STALE_HOURS" \
  || { echo "FAIL: expected a clear invalid-limit message for an empty override, got:"; echo "$out"; exit 1; }

# ============================================================================
# 9. A leading-zero HINDSIGHT_BACKUP_STALE_HOURS (e.g. "08") must not break
#    arithmetic (bash would otherwise try to parse it as invalid octal and
#    error, or silently misread "012" as 10) -- an 8h-old snapshot must
#    pass under limit "08", and a 9h-old one must fail under it.
# ============================================================================
LSF_STAMP="$(date -u -d '-7 hours -30 minutes' +%Y%m%dT%H%M%SZ)"
if ! out="$(HINDSIGHT_BACKUP_STALE_HOURS=08 ./bin/backup-r2.sh daily </dev/null 2>&1)"; then
  echo "FAIL: a 7h30m-old snapshot must pass under HINDSIGHT_BACKUP_STALE_HOURS=08 (=8h), got:"; echo "$out"; exit 1
fi
LSF_STAMP="$(date -u -d '9 hours ago' +%Y%m%dT%H%M%SZ)"
set +e
out="$(HINDSIGHT_BACKUP_STALE_HOURS=08 ./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: a 9h-old snapshot must fail under HINDSIGHT_BACKUP_STALE_HOURS=08 (=8h), got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -q "limit: 08h" \
  || { echo "FAIL: leading-zero limit not reflected correctly in the error message:"; echo "$out"; exit 1; }

# ============================================================================
# 10. A snapshot stamped slightly in the future (within the clock-skew
#     allowance) is still treated as fresh; one far in the future must be
#     refused outright, not silently treated as fresh (a naive age
#     computation would make a future stamp's age negative, always
#     passing the "too old" check no matter how far in the future it is).
# ============================================================================
: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '60 seconds' +%Y%m%dT%H%M%SZ)"
if ! out="$(./bin/backup-r2.sh daily </dev/null 2>&1)"; then
  echo "FAIL: a 60s-in-the-future snapshot (within clock-skew allowance) must be treated as fresh, got:"; echo "$out"; exit 1
fi

: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '2 hours' +%Y%m%dT%H%M%SZ)"
set +e
out="$(./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: a snapshot 2 hours in the future must be refused, not silently treated as fresh, got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -qi "future" \
  || { echo "FAIL: expected a clear 'in the future' message, got:"; echo "$out"; exit 1; }

# ============================================================================
# 11. An invalid/empty HINDSIGHT_BACKUP_STALE_HOURS must never break `6h`
#     mode, which does not use it at all.
# ============================================================================
cat > "$TMP/bin/hs" <<'EOF'
#!/bin/sh
case "$1" in
  exec)
    cat <<'SQL'
--
-- PostgreSQL database dump
--

\restrict FAKEKEY00000000000000000000000000000000000000000000000000000

SET statement_timeout = 0;
SET client_encoding = 'UTF8';

--
-- PostgreSQL database dump complete
--

\unrestrict FAKEKEY00000000000000000000000000000000000000000000000000000
SQL
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/hs"
if ! out="$(HINDSIGHT_BACKUP_STALE_HOURS=notanumber ./bin/backup-r2.sh 6h </dev/null 2>&1)"; then
  echo "FAIL: an invalid HINDSIGHT_BACKUP_STALE_HOURS must not affect 6h mode, which never reads it, got:"; echo "$out"; exit 1
fi
if ! out="$(HINDSIGHT_BACKUP_STALE_HOURS='' ./bin/backup-r2.sh 6h </dev/null 2>&1)"; then
  echo "FAIL: an empty HINDSIGHT_BACKUP_STALE_HOURS must not affect 6h mode either, got:"; echo "$out"; exit 1
fi

# ============================================================================
# 12. HINDSIGHT_BACKUP_STALE_HOURS has a documented upper bound
#     (STALE_LIMIT_MAX_HOURS=8760h, 1 year): exactly at the max must be
#     accepted, one hour above it must be rejected, and two real
#     arithmetic-overflow values (one that made a fresh snapshot read as
#     stale, one that was accepted outright) must both be rejected by
#     digit count alone, never reaching `$(( ))`.
# ============================================================================
: > "$RCLONE_LOG"
LSF_STAMP="$(date -u -d '1 hour ago' +%Y%m%dT%H%M%SZ)"
if ! out="$(HINDSIGHT_BACKUP_STALE_HOURS=8760 ./bin/backup-r2.sh daily </dev/null 2>&1)"; then
  echo "FAIL: HINDSIGHT_BACKUP_STALE_HOURS=8760 (the documented max) must be accepted as a valid limit, got:"; echo "$out"; exit 1
fi

set +e
out="$(HINDSIGHT_BACKUP_STALE_HOURS=8761 ./bin/backup-r2.sh daily </dev/null 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: HINDSIGHT_BACKUP_STALE_HOURS=8761 (one above the documented max) must be rejected, got exit 0:"; echo "$out"; exit 1; }
printf '%s' "$out" | grep -qi "invalid HINDSIGHT_BACKUP_STALE_HOURS" \
  || { echo "FAIL: expected a clear invalid-limit message for 8761, got:"; echo "$out"; exit 1; }

for overflow_value in 2562047788015216 18446744073709551617; do
  set +e
  out="$(HINDSIGHT_BACKUP_STALE_HOURS="$overflow_value" ./bin/backup-r2.sh daily </dev/null 2>&1)"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { echo "FAIL: HINDSIGHT_BACKUP_STALE_HOURS=$overflow_value must be rejected, got exit 0:"; echo "$out"; exit 1; }
  printf '%s' "$out" | grep -qi "invalid HINDSIGHT_BACKUP_STALE_HOURS" \
    || { echo "FAIL: expected a clear invalid-limit message for overflow value $overflow_value, got:"; echo "$out"; exit 1; }
done

echo ok
