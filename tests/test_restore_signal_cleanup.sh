#!/bin/sh
# bin/restore-db.sh --drill must still do its existing cleanup (drop the
# trial database, remove the temp dump) when interrupted by SIGTERM during
# the trial import -- not just on normal success/failure exits -- and must
# exit non-zero without ever reaching "Drill OK".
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

HS_LOG="$TMP/hs.log"
: > "$HS_LOG"
cat > "$TMP/bin/hs" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "HS_LOG_PATH"
case "$1" in
  exec)
    shift
    case "$*" in
      *psql*)
        cat >/dev/null 2>/dev/null || true
        sleep 20
        exit 0 ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
sed -i "s#HS_LOG_PATH#$HS_LOG#" "$TMP/bin/hs"
chmod +x "$TMP/bin/hs"

cat > "$TMP/base.env" <<'EOF'
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=hindsight_db
EOF
: > "$TMP/secrets.env"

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

cd "$TMP"
set +e
timeout --signal=TERM 2 ./bin/restore-db.sh --drill "$TMP/fixture-dump.sql.gz" </dev/null >"$TMP/out.log" 2>"$TMP/err.log"
rc=$?
set -e

[ "$rc" -ne 0 ] || { echo "FAIL: expected a non-zero exit when interrupted mid-trial-import, got 0"; cat "$TMP/out.log"; exit 1; }
grep -q "Drill OK" "$TMP/out.log" && { echo "FAIL: 'Drill OK' must never appear on an interrupted drill"; exit 1; }

grep -q '^exec -T db createdb' "$HS_LOG" || { echo "FAIL: expected the trial createdb call to have happened:"; cat "$HS_LOG"; exit 1; }
grep -q '^exec -T db dropdb' "$HS_LOG" || { echo "FAIL: expected a dropdb cleanup call after the SIGTERM, got:"; cat "$HS_LOG"; exit 1; }

# The temp dump file: find it from the createdb/dropdb era by checking the
# dump-tmp dir is now empty of our own prefix.
leftover="$(find "$TMP/backups/tmp" -maxdepth 1 -name 'hindsight-dump.*' 2>/dev/null)"
[ -z "$leftover" ] || { echo "FAIL: temp dump leaked after SIGTERM: $leftover"; exit 1; }

echo "ok - SIGTERM during trial import: trial DB dropped, temp dump removed, exit $rc"
