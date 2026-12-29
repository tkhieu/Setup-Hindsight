#!/bin/sh
# sweep_stale_dump_tmp (bin/lib/dump.sh), run at the start of bin/backup-r2.sh
# and bin/restore-db.sh right after acquire_ops_lock, must remove a leftover
# dump temp file from a previous SIGKILL'd run (the one case the explicit
# TERM/INT/HUP traps can't catch) -- but must never touch: a file with a
# different name prefix in the same directory, or anything under backups/
# itself (which holds real completed backups, not temp dump files).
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
exit 0
EOF
chmod +x "$TMP/fake-rclone"
export RCLONE_BIN="$TMP/fake-rclone"

# ---- plant a leftover exactly as a SIGKILL'd previous run would: our own
# prefix, inside the dump-tmp directory, owned by us. ----------------------
mkdir -p "$TMP/backups/tmp"
STALE_FILE="$TMP/backups/tmp/hindsight-dump.LEFTOVER.sql.gz"
printf 'leftover bytes from a SIGKILLed run' > "$STALE_FILE"

# ---- plant two things that must NEVER be touched: a differently-prefixed
# file in the SAME directory, and a similarly-named file OUTSIDE it, under
# backups/ itself (real completed backups live there, never temp dumps). --
UNRELATED_IN_TMPDIR="$TMP/backups/tmp/not-ours.sql.gz"
printf 'not a hindsight-dump file' > "$UNRELATED_IN_TMPDIR"
UNRELATED_IN_BACKUPS="$TMP/backups/hindsight-dump.looks-like-ours-but-in-backups.sql.gz"
printf 'this lives in backups/, never swept' > "$UNRELATED_IN_BACKUPS"

cd "$TMP"
./bin/backup-r2.sh 6h </dev/null >"$TMP/out.log" 2>"$TMP/err.log" \
  || { echo "FAIL: run should succeed"; cat "$TMP/err.log"; exit 1; }

[ ! -e "$STALE_FILE" ] || { echo "FAIL: stale leftover '$STALE_FILE' was not swept"; exit 1; }
[ -e "$UNRELATED_IN_TMPDIR" ] || { echo "FAIL: sweep deleted a file that does not match its own prefix: $UNRELATED_IN_TMPDIR"; exit 1; }
[ -e "$UNRELATED_IN_BACKUPS" ] || { echo "FAIL: sweep deleted a file under backups/ itself (must never touch real backups): $UNRELATED_IN_BACKUPS"; exit 1; }

echo "ok - stale leftover swept, unrelated files and backups/ left untouched"
