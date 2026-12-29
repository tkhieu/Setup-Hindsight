#!/bin/sh
# A dump fetched from R2 must be 0600 throughout, including the file
# rclone's local backend actually renames into place -- confirmed
# empirically against the pinned rclone build: its local backend writes a
# SEPARATE "$TMP.<suffix>.partial" file (mode set by ITS OWN umask, not
# $TMP's pre-existing mode) and renames that OVER $TMP on success, which
# resets $TMP's own permission bits too. restore-db.sh must re-assert 600
# on $TMP right after the fetch, not just before it.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin/lib" "$TMP/fakebin"
cp "$SS/bin/restore-db.sh" "$TMP/bin/restore-db.sh"
cp "$SS/bin/lib/env.sh" "$TMP/bin/lib/env.sh"
cp "$SS/bin/lib/dump.sh" "$TMP/bin/lib/dump.sh"
cp "$SS/bin/lib/lock.sh" "$TMP/bin/lib/lock.sh"
chmod +x "$TMP/bin/restore-db.sh"

LIVE_DB=hindsight_db
cat > "$TMP/bin/hs" <<EOF
#!/bin/sh
case "\$1" in
  exec)
    shift
    case "\$*" in
      *"SELECT count"*) echo 1 ;;
    esac
    has_stdin=0
    prev=""
    for a in "\$@"; do
      if [ "\$prev" = "-f" ] && [ "\$a" = "-" ]; then has_stdin=1; fi
      prev="\$a"
    done
    [ "\$has_stdin" = 1 ] && cat >/dev/null
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/hs"

cat > "$TMP/base.env" <<EOF
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=$LIVE_DB
R2_BUCKET=test-bucket
RCLONE_CONFIG=/dev/null
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
EOF
cat > "$TMP/secrets.env" <<EOF
RCLONE_CONFIG_R2_ENDPOINT=http://fake.local
RCLONE_CONFIG_R2_ACCESS_KEY_ID=x
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=y
EOF

cat > "$TMP/fixture-dump.sql" <<'SQL'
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
gzip -c "$TMP/fixture-dump.sql" > "$TMP/fixture-dump.sql.gz"

# fake rclone: reproduces the REAL local-backend behavior this fix guards
# against -- writes a SEPARATE "<dst>.<suffix>.partial" file at mode 644
# (regardless of any umask active here) and renames it OVER <dst>, so
# <dst> itself ends up 644 unless restore-db.sh re-chmods it afterward.
cat > "$TMP/fake-rclone" <<EOF
#!/bin/sh
cmd="\$1"; shift
case "\$cmd" in
  lsf) echo "20990101T000000Z.sql.gz"; exit 0 ;;
  copyto)
    src="\$1"; dst="\$2"
    partial="\$dst.a1b2c3d4.partial"
    cp "$TMP/fixture-dump.sql.gz" "\$partial"
    chmod 644 "\$partial"
    mv "\$partial" "\$dst"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$TMP/fake-rclone"

# fake gunzip ahead of the real one on PATH: on the FIRST "-t" check
# (restore-db.sh's own "verify BEFORE touching anything" step, the very
# next thing it does after its post-fetch chmod), records $TMP's mode
# right then -- before cleanup removes it -- then runs the real gunzip so
# the rest of the run still works normally.
REAL_GUNZIP="$(command -v gunzip)"
MODE_LOG="$TMP/mode.log"
: > "$MODE_LOG"
cat > "$TMP/fakebin/gunzip" <<EOF
#!/bin/sh
if [ "\$1" = "-t" ]; then
  stat -c%a "\$2" >> "$MODE_LOG"
fi
exec "$REAL_GUNZIP" "\$@"
EOF
chmod +x "$TMP/fakebin/gunzip"

cd "$TMP"
PATH="$TMP/fakebin:$PATH" RCLONE_BIN="$TMP/fake-rclone" \
  ./bin/restore-db.sh --drill r2:latest:6h </dev/null >"$TMP/out.log" 2>&1 \
  || { echo "FAIL: drill should succeed"; cat "$TMP/out.log"; exit 1; }

mode="$(sed -n '1p' "$MODE_LOG")"
[ "$mode" = "600" ] || { echo "FAIL: fetched dump was mode $mode right after the R2 fetch, expected 600"; exit 1; }

echo "ok"
