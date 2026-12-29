#!/bin/sh
# A dump fetched from R2 must be 0600 throughout, including the file
# rclone's local backend actually renames into place -- confirmed
# empirically against the pinned rclone build (see also the manual
# throttled-transfer check noted in the PR): its local backend writes a
# SEPARATE "$TMP.<suffix>.partial" file whose mode comes from the
# FETCHING PROCESS's own umask at creation time, not $TMP's pre-existing
# mode, and renames that OVER $TMP on success, which resets $TMP's own
# permission bits too. restore-db.sh must run the fetch itself under a
# scoped `umask 077` so the partial is 0600 from the moment rclone
# creates it, not just re-chmod the FINAL file after the fact -- the fake
# rclone below creates its own partial under whatever umask is ambient
# when IT runs (same as the real one does), instead of hardcoding a mode,
# so this test actually exercises that scoping, not just the backstop
# chmod on the final file.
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
cp "$SS/bin/lib/lock_capacity.sh" "$TMP/bin/lib/lock_capacity.sh"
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
# against -- writes a SEPARATE "<dst>.<suffix>.partial" file whose mode
# comes from WHATEVER UMASK IS AMBIENT when this fake itself runs (just
# `cp`, no explicit chmod -- same as the real local backend) and renames
# it OVER <dst>, so both the partial and (unless restore-db.sh re-chmods
# it) the final <dst> end up however that ambient umask left them. Logs
# the partial's own mode right after creation, before the rename, so the
# test can tell whether restore-db.sh actually scoped `umask 077` around
# this call -- not just whether the FINAL file got re-chmodded afterward.
PARTIAL_MODE_LOG="$TMP/partial-mode.log"
: > "$PARTIAL_MODE_LOG"
cat > "$TMP/fake-rclone" <<EOF
#!/bin/sh
cmd="\$1"; shift
case "\$cmd" in
  lsf) echo "20990101T000000Z.sql.gz"; exit 0 ;;
  copyto)
    src="\$1"; dst="\$2"
    partial="\$dst.a1b2c3d4.partial"
    cp "$TMP/fixture-dump.sql.gz" "\$partial"
    stat -c%a "\$partial" >> "$PARTIAL_MODE_LOG"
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

partial_mode="$(sed -n '1p' "$PARTIAL_MODE_LOG")"
[ "$partial_mode" = "600" ] || { echo "FAIL: rclone's own .partial file was mode $partial_mode at creation (before rename), expected 600 -- the fetch is not actually running under a scoped umask 077"; exit 1; }

mode="$(sed -n '1p' "$MODE_LOG")"
[ "$mode" = "600" ] || { echo "FAIL: fetched dump was mode $mode right after the R2 fetch, expected 600"; exit 1; }

echo "ok"
