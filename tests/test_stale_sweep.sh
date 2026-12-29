#!/bin/sh
# sweep_stale_dump_tmp (bin/lib/dump.sh), run at the start of bin/backup-r2.sh
# and bin/restore-db.sh right after acquire_ops_lock, must remove a leftover
# dump temp file from a previous SIGKILL'd run of THIS checkout (the one case
# the explicit TERM/INT/HUP traps can't catch) -- but must never touch:
#   - a file belonging to a DIFFERENT checkout sharing the same directory
#     (TMPDIR/HINDSIGHT_BACKUP_TMPDIR can point two checkouts at one place,
#     e.g. /var/tmp -- this checkout's ops lock says nothing about that)
#   - a file with a different/unrelated name prefix in the same directory
#   - a symlink, even one whose name matches our own prefix exactly
#   - a directory, even one whose name matches our own prefix exactly
#   - anything under backups/ itself (real completed backups, never temp
#     dumps)
# And skipping any of the above must never abort the caller under `set -e`
# -- sweep_stale_dump_tmp must always return 0.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
TMP="$(mktemp -d)"
RUN_TMP="$(mktemp -d)"
trap 'rm -rf "$TMP" "$RUN_TMP"' EXIT

# shellcheck disable=SC1091
. "$SS/bin/lib/dump.sh"

# ============================================================================
# Part 1: sweep_stale_dump_tmp in isolation, with full control over every
# kind of directory entry it must tell apart.
# ============================================================================
CONFIG_A="$TMP/checkout-a"
CONFIG_B="$TMP/checkout-b"
mkdir -p "$CONFIG_A" "$CONFIG_B"
PREFIX_A="$(dump_tmp_name_prefix "$CONFIG_A")"
PREFIX_B="$(dump_tmp_name_prefix "$CONFIG_B")"
[ "$PREFIX_A" != "$PREFIX_B" ] || { echo "FAIL: two different CONFIG_DIRs produced the same checkout prefix -- test setup is broken"; exit 1; }

SHARED_DIR="$TMP/shared-tmp"
mkdir -p "$SHARED_DIR"

OURS_STALE="$SHARED_DIR/$PREFIX_A.LEFTO1.sql.gz"
printf 'leftover bytes from a SIGKILLed run of checkout A' > "$OURS_STALE"

OTHER_CHECKOUT_ACTIVE="$SHARED_DIR/$PREFIX_B.ACTIVE.sql.gz"
printf 'checkout B dump still being written' > "$OTHER_CHECKOUT_ACTIVE"

UNRELATED_PREFIX="$SHARED_DIR/$DUMP_TMP_PREFIX.not-a-checkout-id.sql.gz"
printf 'shares only the bare hindsight-dump prefix, not our full one' > "$UNRELATED_PREFIX"

SYMLINK_TARGET="$TMP/symlink-target.sql.gz"
printf 'a real file a symlink points at' > "$SYMLINK_TARGET"
OURS_SYMLINK="$SHARED_DIR/$PREFIX_A.SYMLNK.sql.gz"
ln -s "$SYMLINK_TARGET" "$OURS_SYMLINK"

OURS_DANGLING_SYMLINK="$SHARED_DIR/$PREFIX_A.DANGL1.sql.gz"
ln -s "$TMP/does-not-exist.sql.gz" "$OURS_DANGLING_SYMLINK"

OURS_DIRECTORY="$SHARED_DIR/$PREFIX_A.DIRENT.sql.gz"
mkdir -p "$OURS_DIRECTORY"
printf 'a file inside the matching-named directory, must survive too' > "$OURS_DIRECTORY/inner-file"

# Same prefix, but NOT the shape a real generated dump file has (prefix +
# exactly 6 mktemp-filled characters + .sql.gz) -- a plain note someone
# left next to their dumps, named to start with our own prefix by
# coincidence, must never look like a candidate.
OURS_NOTES="$SHARED_DIR/$PREFIX_A.notes"
printf 'a note, not a generated dump file, despite sharing our prefix' > "$OURS_NOTES"

# rclone's own temp file for restore-db.sh's R2 fetch (confirmed
# empirically against the pinned build, v1.76.1: "$TMP.<8-char-suffix>.
# partial") can be the ONLY thing left behind by a SIGKILL mid-fetch --
# $TMP itself may never even have existed as a renamed-into-place file.
# Matches our prefix AND the dump shape, with a trailing partial suffix:
# must be swept.
OURS_STALE_PARTIAL="$SHARED_DIR/$PREFIX_A.LEFTO2.sql.gz.a1b2c3d4.partial"
printf 'partially-fetched bytes from a SIGKILLed run of checkout A' > "$OURS_STALE_PARTIAL"

# Another checkout's own in-flight partial, sharing the shared directory --
# must never be swept by a sweep scoped to checkout A's prefix.
OTHER_CHECKOUT_PARTIAL="$SHARED_DIR/$PREFIX_B.ACTIVE2.sql.gz.deadbeef.partial"
printf 'checkout B dump still being fetched' > "$OTHER_CHECKOUT_PARTIAL"

# Shares our prefix, but the dump-shaped part itself is wrong (missing the
# .sql.gz before .partial) -- must never look like a candidate either.
OURS_WRONG_SHAPE_PARTIAL="$SHARED_DIR/$PREFIX_A.LEFTO3.partial"
printf 'wrong shape, not a real dump-shaped partial' > "$OURS_WRONG_SHAPE_PARTIAL"

# The call itself: under `set -eu`, if sweep_stale_dump_tmp ever returned
# non-zero because it SKIPPED one of the entries above (the symlink, the
# dangling symlink, or the directory), this line would abort the whole
# script right here -- so simply reaching the next line already proves the
# "skipping must never abort the run" requirement.
sweep_stale_dump_tmp "$SHARED_DIR" "$PREFIX_A"

[ ! -e "$OURS_STALE" ] || { echo "FAIL: our own stale leftover '$OURS_STALE' was not swept"; exit 1; }
[ -e "$OTHER_CHECKOUT_ACTIVE" ] || { echo "FAIL: swept another checkout's active file in the shared directory: $OTHER_CHECKOUT_ACTIVE"; exit 1; }
[ -e "$UNRELATED_PREFIX" ] || { echo "FAIL: swept a file that only shares the bare prefix, not our full checkout-specific one: $UNRELATED_PREFIX"; exit 1; }
[ -L "$OURS_SYMLINK" ] || { echo "FAIL: swept (or followed) a symlink matching our own prefix: $OURS_SYMLINK"; exit 1; }
[ -e "$SYMLINK_TARGET" ] || { echo "FAIL: sweep followed a symlink and deleted its target: $SYMLINK_TARGET"; exit 1; }
[ -L "$OURS_DANGLING_SYMLINK" ] || { echo "FAIL: swept a dangling symlink matching our own prefix: $OURS_DANGLING_SYMLINK"; exit 1; }
[ -d "$OURS_DIRECTORY" ] || { echo "FAIL: swept a directory matching our own prefix: $OURS_DIRECTORY"; exit 1; }
[ -e "$OURS_DIRECTORY/inner-file" ] || { echo "FAIL: sweep reached inside a matching-named directory: $OURS_DIRECTORY/inner-file"; exit 1; }
[ -e "$OURS_NOTES" ] || { echo "FAIL: swept a same-prefixed file that is not shaped like a generated dump (*.notes): $OURS_NOTES"; exit 1; }
[ ! -e "$OURS_STALE_PARTIAL" ] || { echo "FAIL: our own stale rclone .partial leftover '$OURS_STALE_PARTIAL' was not swept"; exit 1; }
[ -e "$OTHER_CHECKOUT_PARTIAL" ] || { echo "FAIL: swept another checkout's in-flight .partial file: $OTHER_CHECKOUT_PARTIAL"; exit 1; }
[ -e "$OURS_WRONG_SHAPE_PARTIAL" ] || { echo "FAIL: swept a .partial file whose non-suffix part is not shaped like a generated dump: $OURS_WRONG_SHAPE_PARTIAL"; exit 1; }

# ============================================================================
# Part 1b: dump_tmp_checkout_id must be collision-resistant. The library
# used to derive this id with 32-bit `cksum`, which collides in practice:
# these two exact paths both cksum to 1997184678 (verified against the
# real cksum(1) binary). With sha256 they must produce different prefixes,
# and a sweep scoped to one must never touch the other's file.
# ============================================================================
COLLIDING_PATH_1="/home/ops/checkouts/hindsight-718169249"
COLLIDING_PATH_2="/home/ops/checkouts/hindsight-795713693"
if command -v cksum >/dev/null 2>&1; then
  cksum_1="$(printf '%s' "$COLLIDING_PATH_1" | cksum | cut -d' ' -f1)"
  cksum_2="$(printf '%s' "$COLLIDING_PATH_2" | cksum | cut -d' ' -f1)"
  [ "$cksum_1" = "$cksum_2" ] && [ "$cksum_1" = "1997184678" ] \
    || { echo "FAIL: test fixture assumption broken -- these two paths no longer collide under cksum(1) ($cksum_1 vs $cksum_2)"; exit 1; }
fi
PREFIX_COLLIDE_1="$(dump_tmp_name_prefix "$COLLIDING_PATH_1")"
PREFIX_COLLIDE_2="$(dump_tmp_name_prefix "$COLLIDING_PATH_2")"
[ "$PREFIX_COLLIDE_1" != "$PREFIX_COLLIDE_2" ] \
  || { echo "FAIL: two checkout paths that collide under cksum(1) also collide under dump_tmp_name_prefix -- still not collision-resistant"; exit 1; }

COLLIDE_SHARED_DIR="$TMP/collide-shared-tmp"
mkdir -p "$COLLIDE_SHARED_DIR"
COLLIDE_1_ACTIVE="$COLLIDE_SHARED_DIR/$PREFIX_COLLIDE_1.ACTIVE.sql.gz"
printf 'checkout 1 (ex-colliding path) still active' > "$COLLIDE_1_ACTIVE"
COLLIDE_2_STALE="$COLLIDE_SHARED_DIR/$PREFIX_COLLIDE_2.LEFTO1.sql.gz"
printf 'checkout 2 (ex-colliding path) stale leftover' > "$COLLIDE_2_STALE"
sweep_stale_dump_tmp "$COLLIDE_SHARED_DIR" "$PREFIX_COLLIDE_2"
[ -e "$COLLIDE_1_ACTIVE" ] || { echo "FAIL: swept a formerly cksum-colliding checkout's active file: $COLLIDE_1_ACTIVE"; exit 1; }
[ ! -e "$COLLIDE_2_STALE" ] || { echo "FAIL: did not sweep the genuine leftover of the other formerly-colliding checkout: $COLLIDE_2_STALE"; exit 1; }

# ============================================================================
# Part 2: a bare call against a directory holding ONLY a skippable entry
# (no file ever gets removed) must still return 0, not 1 -- this is exactly
# the `set -e`-abort regression: the old code's last loop iteration, if it
# `continue`d past the only candidate, returned whatever the failed `[ ... ]`
# test left as the function's own status.
# ============================================================================
ONLY_SKIP_DIR="$TMP/only-skip"
mkdir -p "$ONLY_SKIP_DIR"
ln -s "$TMP/also-does-not-exist" "$ONLY_SKIP_DIR/$PREFIX_A.ONLY01.sql.gz"
sweep_stale_dump_tmp "$ONLY_SKIP_DIR" "$PREFIX_A"
rc=$?
[ "$rc" -eq 0 ] || { echo "FAIL: sweep_stale_dump_tmp returned $rc (expected 0) when its only candidate had to be skipped"; exit 1; }

echo "ok - stale leftover swept; other checkouts, unrelated prefixes, symlinks, directories and backups/ left untouched; skip-only sweeps still return 0"

# ============================================================================
# Part 3: end-to-end through bin/backup-r2.sh 6h, so the sweep is proven
# wired up with the real checkout-specific prefix a real run produces (not
# just a prefix this test computed itself the same way the code does).
# ============================================================================
mkdir -p "$RUN_TMP/bin/lib"
cp "$SS/bin/backup-r2.sh" "$RUN_TMP/bin/backup-r2.sh"
cp "$SS/bin/lib/dump.sh" "$RUN_TMP/bin/lib/dump.sh"
cp "$SS/bin/lib/lock.sh" "$RUN_TMP/bin/lib/lock.sh"
chmod +x "$RUN_TMP/bin/backup-r2.sh"

cat > "$RUN_TMP/bin/hs" <<'EOF'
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
chmod +x "$RUN_TMP/bin/hs"

cat > "$RUN_TMP/base.env" <<'EOF'
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=hindsight_db
R2_BUCKET=test-bucket
RCLONE_CONFIG=/dev/null
RCLONE_CONFIG_R2_TYPE=s3
RCLONE_CONFIG_R2_PROVIDER=Cloudflare
RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
EOF
cat > "$RUN_TMP/secrets.env" <<'EOF'
RCLONE_CONFIG_R2_ENDPOINT=http://fake.local
RCLONE_CONFIG_R2_ACCESS_KEY_ID=x
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=y
EOF
cat > "$RUN_TMP/fake-rclone" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$RUN_TMP/fake-rclone"
export RCLONE_BIN="$RUN_TMP/fake-rclone"

# CONFIG_DIR for this run resolves to $RUN_TMP (bin/backup-r2.sh's own
# dirname-based resolution, one level up from bin/) -- compute the matching
# checkout prefix the exact same way the library does, then plant a leftover
# under that real prefix.
mkdir -p "$RUN_TMP/backups/tmp"
RUN_PREFIX="$(dump_tmp_name_prefix "$RUN_TMP")"
REAL_STALE="$RUN_TMP/backups/tmp/$RUN_PREFIX.LEFTO1.sql.gz"
printf 'leftover bytes from a SIGKILLed run' > "$REAL_STALE"
UNRELATED_IN_TMPDIR="$RUN_TMP/backups/tmp/not-ours.sql.gz"
printf 'not a hindsight-dump file' > "$UNRELATED_IN_TMPDIR"
UNRELATED_IN_BACKUPS="$RUN_TMP/backups/$RUN_PREFIX.looks-like-ours-but-in-backups.sql.gz"
printf 'this lives in backups/, never swept' > "$UNRELATED_IN_BACKUPS"

cd "$RUN_TMP"
./bin/backup-r2.sh 6h </dev/null >"$RUN_TMP/out.log" 2>"$RUN_TMP/err.log" \
  || { echo "FAIL: run should succeed"; cat "$RUN_TMP/err.log"; exit 1; }

[ ! -e "$REAL_STALE" ] || { echo "FAIL: stale leftover '$REAL_STALE' was not swept by a real backup-r2.sh 6h run"; exit 1; }
[ -e "$UNRELATED_IN_TMPDIR" ] || { echo "FAIL: sweep deleted a file that does not match its own prefix: $UNRELATED_IN_TMPDIR"; exit 1; }
[ -e "$UNRELATED_IN_BACKUPS" ] || { echo "FAIL: sweep deleted a file under backups/ itself (must never touch real backups): $UNRELATED_IN_BACKUPS"; exit 1; }

echo "ok - end-to-end sweep through backup-r2.sh 6h also confirmed"
