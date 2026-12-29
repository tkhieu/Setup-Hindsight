#!/bin/sh
# restore-db.sh's R2 fetch step backgrounds rclone and tracks its PID
# (RCLONE_PID) specifically so a signal arriving mid-fetch can kill it and
# WAIT for it to actually exit before do_cleanup_restore ever removes its
# ".partial" temp file -- without that explicit wait, rclone could still
# be mid-write (or write a FRESH .partial after a stale one is removed)
# the instant cleanup's own `rm` runs.
#
# This uses a fake rclone that is DELIBERATELY still "writing" when the
# signal arrives: on receiving TERM it checks whether its own .partial
# file still exists BEFORE doing one more write to it, then logs that
# fact. If restore-db.sh's cleanup correctly killed-and-waited before
# removing the partial, the fake rclone's own TERM handler fires (and
# finds the partial still there) BEFORE cleanup's rm ever runs -- so the
# log must say the partial still existed at that moment.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin/lib"
cp "$SS/bin/restore-db.sh" "$TMP/bin/restore-db.sh"
cp "$SS/bin/lib/env.sh" "$TMP/bin/lib/env.sh"
cp "$SS/bin/lib/dump.sh" "$TMP/bin/lib/dump.sh"
cp "$SS/bin/lib/lock.sh" "$TMP/bin/lib/lock.sh"
cp "$SS/bin/lib/lock_capacity.sh" "$TMP/bin/lib/lock_capacity.sh"
chmod +x "$TMP/bin/restore-db.sh"

RCLONE_LOG="$TMP/rclone.log"
: > "$RCLONE_LOG"

# Fake rclone: `copyto r2:bucket/key <dest>` creates <dest>.fakesfx.partial
# (mimicking the real local backend's own separate-partial-file behaviour
# restore-db.sh's own fetch-step comment describes), writes one chunk,
# then polls for up to 10s. On TERM, it records whether the partial file
# still exists RIGHT THEN (before its own append recreates it), writes one
# more chunk to prove it kept writing after the signal, and exits.
cat > "$TMP/bin/rclone" <<EOF
#!/bin/sh
dest="\$3"
partial="\${dest}.fakesfx.partial"
: > "\$partial"
printf 'first-chunk\n' >> "\$partial"
term=0
trap 'term=1' TERM
i=0
while [ "\$i" -lt 100 ]; do
  if [ "\$term" = 1 ]; then
    if [ -f "\$partial" ]; then existed="yes"; else existed="no"; fi
    printf 'final-chunk-after-term\n' >> "\$partial"
    echo "existed_before_final_write=\$existed" >> "$RCLONE_LOG"
    exit 0
  fi
  sleep 0.1
  i=\$((i + 1))
done
echo "existed_before_final_write=never-signalled" >> "$RCLONE_LOG"
EOF
chmod +x "$TMP/bin/rclone"

cat > "$TMP/base.env" <<'EOF'
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=hindsight_db
EOF
cat > "$TMP/secrets.env" <<'EOF'
R2_BUCKET=fake-bucket
RCLONE_CONFIG_R2_ENDPOINT=https://example.invalid
RCLONE_CONFIG_R2_ACCESS_KEY_ID=fake
RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=fake
EOF

cd "$TMP"
set +e
timeout --signal=TERM 2 env RCLONE_BIN="$TMP/bin/rclone" ./bin/restore-db.sh --yes --no-start "r2:db/6h/fake.sql.gz" \
  </dev/null >"$TMP/out.log" 2>"$TMP/err.log"
rc=$?
set -e
cd "$HERE"

[ "$rc" -ne 0 ] || { echo "FAIL: expected a non-zero exit when interrupted mid-fetch"; cat "$TMP/out.log" "$TMP/err.log"; exit 1; }

[ -s "$RCLONE_LOG" ] || { echo "FAIL: the fake rclone never logged anything -- it may never have been signalled at all"; cat "$TMP/err.log"; exit 1; }
grep -q "existed_before_final_write=yes" "$RCLONE_LOG" \
  || { echo "FAIL: the partial file was already gone by the time the fake rclone's TERM handler ran -- cleanup did not wait for rclone to exit first:"; cat "$RCLONE_LOG"; exit 1; }

leftover="$(find "$TMP" -maxdepth 2 -name '*.partial' 2>/dev/null)"
[ -z "$leftover" ] || { echo "FAIL: a .partial file was left behind after restore-db.sh exited: $leftover"; exit 1; }

echo "ok - SIGTERM mid-fetch: rclone is killed and waited-for before its .partial is removed, and no leftover remains"
