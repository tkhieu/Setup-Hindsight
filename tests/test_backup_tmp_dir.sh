#!/bin/sh
# bin/backup-r2.sh (6h) and bin/restore-db.sh must never put a full dump
# under /tmp by default: with no TMPDIR/HINDSIGHT_BACKUP_TMPDIR set, the
# dump has to land under CONFIG_DIR/backups/tmp (disk-backed), not /tmp (a
# RAM-backed tmpfs with a small per-user quota on the real server). An
# explicitly set TMPDIR must still win. HINDSIGHT_BACKUP_TMPDIR must be
# honoured when TMPDIR is unset. A missing/unwritable chosen directory
# must fail loudly, not silently fall back to /tmp. Dump files must be
# mode 0600.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin/lib"
cp "$SS/bin/backup-r2.sh" "$SS/bin/restore-db.sh" "$TMP/bin/"
cp "$SS/bin/lib/dump.sh" "$SS/bin/lib/lock.sh" "$SS/bin/lib/env.sh" "$SS/bin/lib/lock_capacity.sh" "$TMP/bin/lib/"
chmod +x "$TMP/bin/backup-r2.sh" "$TMP/bin/restore-db.sh"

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

cat > "$TMP/fake-rclone" <<'EOF'
#!/bin/sh
cmd="$1"; shift
case "$cmd" in
  lsf) echo "20260101T000000Z.sql.gz"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/fake-rclone"
export RCLONE_BIN="$TMP/fake-rclone"

# ============================================================================
# 1. Default (no TMPDIR, no HINDSIGHT_BACKUP_TMPDIR): dump must land under
#    CONFIG_DIR/backups/tmp, never directly under /tmp.
# ============================================================================
cd "$TMP"
env -u TMPDIR -u HINDSIGHT_BACKUP_TMPDIR RCLONE_BIN="$RCLONE_BIN" \
  ./bin/backup-r2.sh 6h </dev/null >"$TMP/out1.log" 2>"$TMP/err1.log" \
  || { echo "FAIL: default-dir run should succeed"; cat "$TMP/err1.log"; exit 1; }

dump_path="$(sed -n 's/^.*dump -> \(.*\) (local)$/\1/p' "$TMP/out1.log")"
case "$dump_path" in
  "$TMP/backups/tmp/"*) ;;
  *) echo "FAIL: default dump path '$dump_path' is not under CONFIG_DIR/backups/tmp (got '$dump_path')"; exit 1 ;;
esac
[ -e "$dump_path" ] && { echo "FAIL: dump file should have been cleaned up after a successful run"; exit 1; }

# ============================================================================
# 2. An explicitly set TMPDIR must still win over the new default.
# ============================================================================
EXPLICIT_DIR="$TMP/explicit-tmpdir"
mkdir -p "$EXPLICIT_DIR"
TMPDIR="$EXPLICIT_DIR" ./bin/backup-r2.sh 6h </dev/null >"$TMP/out2.log" 2>"$TMP/err2.log" \
  || { echo "FAIL: explicit TMPDIR run should succeed"; cat "$TMP/err2.log"; exit 1; }
dump_path2="$(sed -n 's/^.*dump -> \(.*\) (local)$/\1/p' "$TMP/out2.log")"
case "$dump_path2" in
  "$EXPLICIT_DIR/"*) ;;
  *) echo "FAIL: explicit TMPDIR was not honoured, got '$dump_path2'"; exit 1 ;;
esac

# ============================================================================
# 3. HINDSIGHT_BACKUP_TMPDIR must be honoured when TMPDIR is unset.
# ============================================================================
OVERRIDE_DIR="$TMP/override-dir"
mkdir -p "$OVERRIDE_DIR"
env -u TMPDIR HINDSIGHT_BACKUP_TMPDIR="$OVERRIDE_DIR" RCLONE_BIN="$RCLONE_BIN" \
  ./bin/backup-r2.sh 6h </dev/null >"$TMP/out3.log" 2>"$TMP/err3.log" \
  || { echo "FAIL: HINDSIGHT_BACKUP_TMPDIR run should succeed"; cat "$TMP/err3.log"; exit 1; }
dump_path3="$(sed -n 's/^.*dump -> \(.*\) (local)$/\1/p' "$TMP/out3.log")"
case "$dump_path3" in
  "$OVERRIDE_DIR/"*) ;;
  *) echo "FAIL: HINDSIGHT_BACKUP_TMPDIR was not honoured, got '$dump_path3'"; exit 1 ;;
esac

# ============================================================================
# 4a. An explicitly set TMPDIR that does NOT exist must fail loudly and
#     must NOT be auto-created (only the built-in default, backups/tmp, is
#     ever `mkdir -p`'d) -- a typo'd or wrong-filesystem override must be
#     caught, not silently conjured into existence.
# ============================================================================
MISSING_EXPLICIT_DIR="$TMP/this-does-not-exist-yet/nested"
set +e
env -u HINDSIGHT_BACKUP_TMPDIR TMPDIR="$MISSING_EXPLICIT_DIR" RCLONE_BIN="$RCLONE_BIN" \
  ./bin/backup-r2.sh 6h </dev/null >"$TMP/out4a.log" 2>"$TMP/err4a.log"
rc4a=$?
set -e
[ "$rc4a" -ne 0 ] || { echo "FAIL: a missing explicit TMPDIR should make backup-r2.sh fail"; exit 1; }
grep -qi "not writable\|does not exist" "$TMP/err4a.log" \
  || { echo "FAIL: expected a clear missing/not-writable error, got:"; cat "$TMP/err4a.log"; exit 1; }
[ ! -e "$MISSING_EXPLICIT_DIR" ] \
  || { echo "FAIL: an explicitly set TMPDIR was auto-created -- it must never be (only the built-in default is)"; exit 1; }

# ============================================================================
# 4b. An explicitly set TMPDIR that exists but is not writable must also
#     fail loudly.
# ============================================================================
UNWRITABLE_DIR="$TMP/unwritable-tmpdir"
mkdir -p "$UNWRITABLE_DIR"
chmod 500 "$UNWRITABLE_DIR"
set +e
env -u HINDSIGHT_BACKUP_TMPDIR TMPDIR="$UNWRITABLE_DIR" RCLONE_BIN="$RCLONE_BIN" \
  ./bin/backup-r2.sh 6h </dev/null >"$TMP/out4b.log" 2>"$TMP/err4b.log"
rc4b=$?
set -e
chmod 700 "$UNWRITABLE_DIR"
[ "$rc4b" -ne 0 ] || { echo "FAIL: an unwritable TMPDIR should make backup-r2.sh fail"; exit 1; }
grep -qi "not writable" "$TMP/err4b.log" \
  || { echo "FAIL: expected a clear 'not writable' error, got:"; cat "$TMP/err4b.log"; exit 1; }

# ============================================================================
# 5. Dump files are private (mode 0600) -- captured mid-run via a slow fake
#    hs so the file still exists to stat.
# ============================================================================
SLOW_TMP="$(mktemp -d)"
cat > "$TMP/bin/hs" <<EOF
#!/bin/sh
case "\$1" in
  exec) printf '%s\n' "dump bytes" > "$SLOW_TMP/marker"; sleep 5; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/hs"
( ./bin/backup-r2.sh 6h </dev/null >/dev/null 2>&1 & echo $! > "$TMP/bg.pid" )
i=0
while [ ! -f "$SLOW_TMP/marker" ] && [ "$i" -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
tmp_file="$(find "$TMP/backups/tmp" -maxdepth 1 -type f -name 'hindsight-dump.*' 2>/dev/null | head -1)"
[ -n "$tmp_file" ] || { echo "FAIL: could not find the in-flight dump temp file to check its mode"; exit 1; }
mode="$(stat -c '%a' "$tmp_file")"
kill -TERM "$(cat "$TMP/bg.pid")" 2>/dev/null || true
wait "$(cat "$TMP/bg.pid")" 2>/dev/null || true
[ "$mode" = "600" ] || { echo "FAIL: dump temp file mode was '$mode', expected 600"; exit 1; }
rm -rf "$SLOW_TMP"

echo ok
