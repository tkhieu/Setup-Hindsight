#!/bin/sh
# bin/restore-db.sh must actually WRITE its fetched/copied dump into the
# directory dump_tmp_dir() resolves (CONFIG_DIR/backups/tmp by default, or
# an explicit TMPDIR/HINDSIGHT_BACKUP_TMPDIR override) -- not just create
# that directory and then hand `rclone`/`cp` some other path. A mutated
# restore-db.sh that creates backups/tmp but still fetches into /tmp would
# pass every OTHER existing test (none of them inspect the actual
# destination argument given to rclone/cp), so this test intercepts both
# the local-file `cp` and the `rclone copyto` call and asserts their real
# destination argument, for both the default directory and an explicit
# override, and for both a local-file source and an r2: source.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

LIVE_DB=hindsight_db

make_sandbox() {  # make_sandbox <dir>
  dir="$1"
  mkdir -p "$dir/bin/lib" "$dir/fakebin"
  cp "$SS/bin/restore-db.sh" "$dir/bin/restore-db.sh"
  cp "$SS/bin/lib/env.sh" "$dir/bin/lib/env.sh"
  cp "$SS/bin/lib/dump.sh" "$dir/bin/lib/dump.sh"
  cp "$SS/bin/lib/lock.sh" "$dir/bin/lib/lock.sh"
  cp "$SS/bin/lib/lock_capacity.sh" "$dir/bin/lib/lock_capacity.sh"
  chmod +x "$dir/bin/restore-db.sh"

  cat > "$dir/bin/hs" <<EOF
#!/bin/sh
case "\$1" in
  exec)
    shift
    db=""
    prev=""
    for a in "\$@"; do
      if [ "\$prev" = "-d" ]; then db="\$a"; fi
      prev="\$a"
    done
    if [ -z "\$db" ]; then
      for a in "\$@"; do db="\$a"; done
    fi
    case "\$*" in
      *pg_isready*) : ;;  # read-only readiness check -- restore-db.sh's shared "ensure db is up" preflight (now run for --drill too) issues this against the live db NAME, which is fine; it never mutates anything
      *)
        if [ "\$db" = "$LIVE_DB" ]; then
          echo "fake-hs: VIOLATION: touched live db '$LIVE_DB'" >&2
          exit 9
        fi
        ;;
    esac
    has_stdin=0
    prev=""
    for a in "\$@"; do
      if [ "\$prev" = "-f" ] && [ "\$a" = "-" ]; then has_stdin=1; fi
      prev="\$a"
    done
    [ "\$has_stdin" = 1 ] && cat >/dev/null
    case "\$*" in
      *"SELECT count"*) echo 5 ;;
    esac
    exit 0 ;;
  *)
    exit 0 ;;
esac
EOF
  chmod +x "$dir/bin/hs"

  cat > "$dir/base.env" <<EOF
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=$LIVE_DB
R2_BUCKET=test-bucket
RCLONE_CONFIG=/dev/null
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
EOF
  cat > "$dir/secrets.env" <<EOF
RCLONE_CONFIG_R2_ENDPOINT=http://fake.local
RCLONE_CONFIG_R2_ACCESS_KEY_ID=x
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=y
EOF

  # A dump shaped enough to pass bin/lib/dump.sh's structural check.
  cat > "$dir/fixture-dump.sql" <<'SQL'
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
  gzip -c "$dir/fixture-dump.sql" > "$dir/fixture-dump.sql.gz"

  # A fake `cp` ahead of the real one on PATH: logs its exact argv, then
  # performs the real copy so the rest of the run still works.
  REAL_CP="$(command -v cp)"
  cat > "$dir/fakebin/cp" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$dir/cp.log"
exec "$REAL_CP" "\$@"
EOF
  chmod +x "$dir/fakebin/cp"

  # fake rclone: logs copyto's exact destination argument, then performs a
  # real local copy so assert_valid_pg_dump has real bytes to check.
  cat > "$dir/fake-rclone" <<EOF
#!/bin/sh
cmd="\$1"; shift
case "\$cmd" in
  lsf) echo "20990101T000000Z.sql.gz"; exit 0 ;;
  copyto)
    src="\$1"; dst="\$2"
    printf '%s\n' "\$dst" >> "$dir/rclone-dest.log"
    case "\$src" in
      r2:*) cp "$dir/fixture-dump.sql.gz" "\$dst" ;;
      *) exit 0 ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$dir/fake-rclone"
}

# ============================================================================
# 1. Default directory: both the local-file `cp` destination and the r2
#    `rclone copyto` destination must land under CONFIG_DIR/backups/tmp.
# ============================================================================
DEFAULT_DIR="$(mktemp -d)"
trap 'rm -rf "$DEFAULT_DIR"' EXIT
make_sandbox "$DEFAULT_DIR"
( cd "$DEFAULT_DIR" && PATH="$DEFAULT_DIR/fakebin:$PATH" RCLONE_BIN="$DEFAULT_DIR/fake-rclone" \
    env -u TMPDIR -u HINDSIGHT_BACKUP_TMPDIR \
    ./bin/restore-db.sh --drill "$DEFAULT_DIR/fixture-dump.sql.gz" </dev/null >"$DEFAULT_DIR/out-local.log" 2>&1 ) \
  || { echo "FAIL: default-dir local-source drill should succeed"; cat "$DEFAULT_DIR/out-local.log"; exit 1; }
cp_dest="$(sed -n '1p' "$DEFAULT_DIR/cp.log" | awk '{print $NF}')"
case "$cp_dest" in
  "$DEFAULT_DIR/backups/tmp/"*) ;;
  *) echo "FAIL: local-source cp destination '$cp_dest' is not under CONFIG_DIR/backups/tmp"; exit 1 ;;
esac

( cd "$DEFAULT_DIR" && PATH="$DEFAULT_DIR/fakebin:$PATH" RCLONE_BIN="$DEFAULT_DIR/fake-rclone" \
    env -u TMPDIR -u HINDSIGHT_BACKUP_TMPDIR \
    ./bin/restore-db.sh --drill r2:latest:6h </dev/null >"$DEFAULT_DIR/out-r2.log" 2>&1 ) \
  || { echo "FAIL: default-dir r2-source drill should succeed"; cat "$DEFAULT_DIR/out-r2.log"; exit 1; }
rclone_dest="$(tail -1 "$DEFAULT_DIR/rclone-dest.log")"
case "$rclone_dest" in
  "$DEFAULT_DIR/backups/tmp/"*) ;;
  *) echo "FAIL: r2-source rclone copyto destination '$rclone_dest' is not under CONFIG_DIR/backups/tmp"; exit 1 ;;
esac

# ============================================================================
# 2. Explicit HINDSIGHT_BACKUP_TMPDIR override: both destinations must land
#    under the override directory, not CONFIG_DIR/backups/tmp.
# ============================================================================
OVERRIDE_DIR_HOME="$(mktemp -d)"
trap 'rm -rf "$DEFAULT_DIR" "$OVERRIDE_DIR_HOME"' EXIT
make_sandbox "$OVERRIDE_DIR_HOME"
OVERRIDE_DIR="$OVERRIDE_DIR_HOME/override-dir"
mkdir -p "$OVERRIDE_DIR"

( cd "$OVERRIDE_DIR_HOME" && PATH="$OVERRIDE_DIR_HOME/fakebin:$PATH" RCLONE_BIN="$OVERRIDE_DIR_HOME/fake-rclone" \
    env -u TMPDIR HINDSIGHT_BACKUP_TMPDIR="$OVERRIDE_DIR" \
    ./bin/restore-db.sh --drill "$OVERRIDE_DIR_HOME/fixture-dump.sql.gz" </dev/null >"$OVERRIDE_DIR_HOME/out-local.log" 2>&1 ) \
  || { echo "FAIL: override-dir local-source drill should succeed"; cat "$OVERRIDE_DIR_HOME/out-local.log"; exit 1; }
cp_dest2="$(sed -n '1p' "$OVERRIDE_DIR_HOME/cp.log" | awk '{print $NF}')"
case "$cp_dest2" in
  "$OVERRIDE_DIR/"*) ;;
  *) echo "FAIL: local-source cp destination '$cp_dest2' is not under the HINDSIGHT_BACKUP_TMPDIR override"; exit 1 ;;
esac

( cd "$OVERRIDE_DIR_HOME" && PATH="$OVERRIDE_DIR_HOME/fakebin:$PATH" RCLONE_BIN="$OVERRIDE_DIR_HOME/fake-rclone" \
    env -u TMPDIR HINDSIGHT_BACKUP_TMPDIR="$OVERRIDE_DIR" \
    ./bin/restore-db.sh --drill r2:latest:6h </dev/null >"$OVERRIDE_DIR_HOME/out-r2.log" 2>&1 ) \
  || { echo "FAIL: override-dir r2-source drill should succeed"; cat "$OVERRIDE_DIR_HOME/out-r2.log"; exit 1; }
rclone_dest2="$(tail -1 "$OVERRIDE_DIR_HOME/rclone-dest.log")"
case "$rclone_dest2" in
  "$OVERRIDE_DIR/"*) ;;
  *) echo "FAIL: r2-source rclone copyto destination '$rclone_dest2' is not under the HINDSIGHT_BACKUP_TMPDIR override"; exit 1 ;;
esac

echo "ok - restore-db.sh writes both local-source and r2-source dumps into the actual resolved tmp directory, default and override alike"
