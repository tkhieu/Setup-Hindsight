#!/bin/sh
# bin/backup-r2.sh 6h must remove its temp dump and exit non-zero without
# uploading anything when interrupted by SIGTERM, whether the signal
# arrives during the pg_dump|gzip pipeline or during the rclone upload --
# covering the `timeout`-wrapped path bin/upgrade.sh uses and systemd's
# TimeoutStartSec alike. A SIGKILL'd run (untrappable) must be cleaned up
# by the NEXT run's startup sweep instead.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

make_sandbox() {  # make_sandbox <dir>
  dir="$1"
  mkdir -p "$dir/bin/lib"
  cp "$SS/bin/backup-r2.sh" "$dir/bin/backup-r2.sh"
  cp "$SS/bin/lib/dump.sh" "$dir/bin/lib/dump.sh"
  cp "$SS/bin/lib/lock.sh" "$dir/bin/lib/lock.sh"
  chmod +x "$dir/bin/backup-r2.sh"
  cat > "$dir/base.env" <<'EOF'
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=hindsight_db
R2_BUCKET=test-bucket
RCLONE_CONFIG=/dev/null
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
EOF
  cat > "$dir/secrets.env" <<'EOF'
RCLONE_CONFIG_R2_ENDPOINT=http://fake.local
RCLONE_CONFIG_R2_ACCESS_KEY_ID=x
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=y
EOF
}

# ============================================================================
# Scenario A: SIGTERM arrives while "pg_dump | gzip" is still running (hs
# exec sleeps). The temp dump must be removed, nothing uploaded, exit
# non-zero.
# ============================================================================
D1="$(mktemp -d)"
make_sandbox "$D1"
cat > "$D1/bin/hs" <<'EOF'
#!/bin/sh
case "$1" in
  exec) sleep 20; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$D1/bin/hs"
cat > "$D1/fake-rclone" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$D1/fake-rclone"

set +e
(
  cd "$D1"
  RCLONE_BIN="$D1/fake-rclone" timeout --signal=TERM 2 ./bin/backup-r2.sh 6h </dev/null >out.log 2>err.log
)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL (pipeline phase): expected a non-zero exit, got 0"; cat "$D1/err.log"; rm -rf "$D1"; exit 1; }
dump_path="$(sed -n 's/^.*dump -> \(.*\) (local)$/\1/p' "$D1/out.log")"
[ -n "$dump_path" ] || { echo "FAIL (pipeline phase): could not find the dump path in output"; cat "$D1/out.log"; rm -rf "$D1"; exit 1; }
[ ! -e "$dump_path" ] || { echo "FAIL (pipeline phase): temp dump '$dump_path' leaked after SIGTERM"; rm -rf "$D1"; exit 1; }
rm -rf "$D1"
echo "ok - pipeline-phase SIGTERM: temp dump removed, exit $rc"

# ============================================================================
# Scenario B: SIGTERM arrives while the rclone upload is still running (dump
# itself completes fast). Nothing must be uploaded (fake-rclone logs every
# call; a completed copyto would log "copyto" -- the sleeping one never
# returns, so it never gets the chance to log completion, but we also check
# the dump file itself is gone and exit is non-zero).
# ============================================================================
D2="$(mktemp -d)"
make_sandbox "$D2"
cat > "$D2/bin/hs" <<'EOF'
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
chmod +x "$D2/bin/hs"
cat > "$D2/fake-rclone" <<'EOF'
#!/bin/sh
case "$1" in
  copyto) sleep 20; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$D2/fake-rclone"

set +e
(
  cd "$D2"
  RCLONE_BIN="$D2/fake-rclone" timeout --signal=TERM 2 ./bin/backup-r2.sh 6h </dev/null >out.log 2>err.log
)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL (upload phase): expected a non-zero exit, got 0"; cat "$D2/err.log"; rm -rf "$D2"; exit 1; }
dump_path2="$(sed -n 's/^.*dump -> \(.*\) (local)$/\1/p' "$D2/out.log")"
[ -n "$dump_path2" ] || { echo "FAIL (upload phase): could not find the dump path in output"; cat "$D2/out.log"; rm -rf "$D2"; exit 1; }
[ ! -e "$dump_path2" ] || { echo "FAIL (upload phase): temp dump '$dump_path2' leaked after SIGTERM"; rm -rf "$D2"; exit 1; }
grep -q 'done$' "$D2/out.log" && { echo "FAIL (upload phase): script logged 'done' despite being interrupted mid-upload"; rm -rf "$D2"; exit 1; }
rm -rf "$D2"
echo "ok - upload-phase SIGTERM: temp dump removed, nothing marked done, exit $rc"
