#!/bin/sh
# --drill's contract is "real DB/app untouched" -- `hs up -d db` is NOT
# side-effect-free on an already-running container: `docker compose up`
# RECREATES a service whose actual container config differs from
# compose.yaml's current desired state (exactly the state right after a
# compose.yaml change like this PR's own max_locks_per_transaction is
# pulled but not yet manually applied on a given host). A drill must
# never call it, in either of the two cases that could reach this step:
#   1. db is already reachable -- drill must proceed WITHOUT calling
#      `up -d db` at all, recreating or not.
#   2. db is not reachable at all -- drill must refuse with a clear
#      message, NOT try to start (or recreate) it itself.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

LIVE_DB=hindsight_db

make_sandbox() {  # make_sandbox <dir> <db-reachable: 0|1>
  dir="$1" reachable="$2"
  mkdir -p "$dir/bin/lib"
  cp "$SS/bin/restore-db.sh" "$dir/bin/restore-db.sh"
  cp "$SS/bin/lib/env.sh" "$dir/bin/lib/env.sh"
  cp "$SS/bin/lib/dump.sh" "$dir/bin/lib/dump.sh"
  cp "$SS/bin/lib/lock.sh" "$dir/bin/lib/lock.sh"
  cp "$SS/bin/lib/lock_capacity.sh" "$dir/bin/lib/lock_capacity.sh"
  chmod +x "$dir/bin/restore-db.sh"

  cat > "$dir/bin/hs" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$dir/hs.log"
case "\$1" in
  up)
    echo "fake-hs: VIOLATION: --drill called 'hs \$*' -- it must never start or recreate db itself" >&2
    exit 9 ;;
  exec)
    shift
    if [ "$reachable" = 0 ]; then
      echo "fake-hs: db not reachable (simulated)" >&2
      exit 1
    fi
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
  chmod +x "$dir/bin/hs"

  cat > "$dir/base.env" <<EOF
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=$LIVE_DB
EOF
  : > "$dir/secrets.env"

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
}

# ============================================================================
# 1. db already reachable: drill must succeed WITHOUT ever calling `hs up`.
# ============================================================================
T1="$(mktemp -d)"
trap 'rm -rf "$T1"' EXIT
make_sandbox "$T1" 1
cd "$T1"
if ! out="$(./bin/restore-db.sh --drill "$T1/fixture-dump.sql.gz" </dev/null 2>&1)"; then
  echo "FAIL: drill should succeed when db is already reachable"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -q "Drill OK" || { echo "FAIL: missing 'Drill OK':"; echo "$out"; exit 1; }
grep -qE '^up ' "$T1/hs.log" && { echo "FAIL: drill called 'hs up ...' even though db was already reachable:"; cat "$T1/hs.log"; exit 1; }
cd - >/dev/null
rm -rf "$T1"
trap - EXIT

# ============================================================================
# 2. db NOT reachable at all: drill must refuse with a clear message, and
#    still never call `hs up` (must not try to fix this itself).
# ============================================================================
T2="$(mktemp -d)"
trap 'rm -rf "$T2"' EXIT
make_sandbox "$T2" 0
cd "$T2"
if out="$(./bin/restore-db.sh --drill "$T2/fixture-dump.sql.gz" </dev/null 2>&1)"; then
  echo "FAIL: expected drill to refuse when db is not reachable at all"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "not reachable" || { echo "FAIL: refusal message is not clear about db being unreachable:"; echo "$out"; exit 1; }
grep -qE '^up ' "$T2/hs.log" && { echo "FAIL: drill called 'hs up ...' while trying to handle db being unreachable:"; cat "$T2/hs.log"; exit 1; }
cd - >/dev/null
rm -rf "$T2"
trap - EXIT

echo "ok"
