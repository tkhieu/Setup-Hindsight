#!/bin/sh
# do_cleanup_restore's own cleanup of a leftover rclone ".partial" sibling
# (see restore-db.sh's EXIT-trap handler) must work even when $TMP's
# directory contains a space -- e.g. an operator-set TMPDIR/
# HINDSIGHT_BACKUP_TMPDIR override with one. An earlier version used
# `rm -f $TMP.*.partial` with $TMP itself unquoted: word-splitting on a
# space in $TMP's own path breaks the glob into unintended pieces, and the
# partial is never removed. This drives an R2 drill through a TMPDIR with
# a space in its name, with a fake rclone that (realistically) leaves an
# extra, unrelated ".partial" sibling of $TMP behind after a successful
# fetch, and asserts it is gone once the drill exits cleanly.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

WORKDIR="$ROOT/work"
TMPDIR_WITH_SPACE="$ROOT/tmp dir with space"
mkdir -p "$WORKDIR/bin/lib" "$WORKDIR/fakebin" "$TMPDIR_WITH_SPACE"
cp "$SS/bin/restore-db.sh" "$WORKDIR/bin/restore-db.sh"
cp "$SS/bin/lib/env.sh" "$WORKDIR/bin/lib/env.sh"
cp "$SS/bin/lib/dump.sh" "$WORKDIR/bin/lib/dump.sh"
cp "$SS/bin/lib/lock.sh" "$WORKDIR/bin/lib/lock.sh"
cp "$SS/bin/lib/lock_capacity.sh" "$WORKDIR/bin/lib/lock_capacity.sh"
chmod +x "$WORKDIR/bin/restore-db.sh"

LIVE_DB=hindsight_db
cat > "$WORKDIR/bin/hs" <<EOF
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
chmod +x "$WORKDIR/bin/hs"

cat > "$WORKDIR/base.env" <<EOF
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=$LIVE_DB
R2_BUCKET=test-bucket
RCLONE_CONFIG=/dev/null
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
EOF
cat > "$WORKDIR/secrets.env" <<EOF
RCLONE_CONFIG_R2_ENDPOINT=http://fake.local
RCLONE_CONFIG_R2_ACCESS_KEY_ID=x
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=y
EOF

cat > "$WORKDIR/fixture-dump.sql" <<'SQL'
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
gzip -c "$WORKDIR/fixture-dump.sql" > "$WORKDIR/fixture-dump.sql.gz"

# fake rclone: performs a normal successful copyto (partial -> rename),
# but ALSO leaves an extra, unrelated stray ".partial" sibling of the
# SAME $TMP behind afterward -- representing a leftover from e.g. a
# retried transfer attempt that rclone itself did not clean up. This
# stray file is what do_cleanup_restore's own end-of-run sweep must still
# catch, inside the space-containing directory.
STRAY_LOG="$WORKDIR/stray.log"
: > "$STRAY_LOG"
cat > "$WORKDIR/fake-rclone" <<EOF
#!/bin/sh
cmd="\$1"; shift
case "\$cmd" in
  lsf) echo "20990101T000000Z.sql.gz"; exit 0 ;;
  copyto)
    src="\$1"; dst="\$2"
    partial="\$dst.a1b2c3d4.partial"
    cp "$WORKDIR/fixture-dump.sql.gz" "\$partial"
    mv "\$partial" "\$dst"
    stray="\$dst.deadbeef.partial"
    cp "$WORKDIR/fixture-dump.sql.gz" "\$stray"
    printf '%s\n' "\$stray" >> "$STRAY_LOG"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$WORKDIR/fake-rclone"

cd "$WORKDIR"
PATH="$WORKDIR/fakebin:$PATH" RCLONE_BIN="$WORKDIR/fake-rclone" \
  HINDSIGHT_BACKUP_TMPDIR="$TMPDIR_WITH_SPACE" \
  ./bin/restore-db.sh --drill r2:latest:6h </dev/null >"$WORKDIR/out.log" 2>&1 \
  || { echo "FAIL: drill should succeed"; cat "$WORKDIR/out.log"; exit 1; }

stray_path="$(sed -n '1p' "$STRAY_LOG")"
[ -n "$stray_path" ] || { echo "FAIL: test setup broken -- fake rclone never recorded the stray partial's path"; exit 1; }
case "$stray_path" in
  "$TMPDIR_WITH_SPACE"/*) ;;
  *) echo "FAIL: test setup broken -- stray partial '$stray_path' is not under the space-containing TMPDIR"; exit 1 ;;
esac
[ ! -e "$stray_path" ] || { echo "FAIL: stray leftover partial '$stray_path' (inside a space-containing directory) was NOT removed by cleanup"; exit 1; }

echo "ok"
