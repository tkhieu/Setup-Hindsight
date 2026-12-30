#!/bin/sh
# upgrade.sh's lock-table-capacity preflight (bin/lib/lock_capacity.sh's
# live_lock_counts + lock_capacity_assess) must run against the LIVE
# catalog and refuse BEFORE touching anything -- before even `hs pull`,
# let alone `hs stop` -- when the current database already has more
# lock-worthy objects (plus its busiest table) than half of
# max_locks_per_transaction x (max_connections + max_prepared_transactions)
# allows. A dump taken moments later by this same upgrade's own backup
# step (or needed again by a rollback) would hit the exact same risk, so
# refusing here, before anything is touched, is strictly safer than
# discovering it partway through.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

setup_common() {  # setup_common <dir>
  dir="$1"
  mkdir -p "$dir/bin/lib" "$dir/backups"
  cp "$SS/bin/upgrade.sh" "$dir/bin/upgrade.sh"
  cp "$SS/bin/backup.sh" "$dir/bin/backup.sh"
  cp "$SS/bin/lib/env.sh" "$dir/bin/lib/env.sh"
  cp "$SS/bin/lib/dump.sh" "$dir/bin/lib/dump.sh"
  cp "$SS/bin/lib/lock.sh" "$dir/bin/lib/lock.sh"
  cp "$SS/bin/lib/lock_capacity.sh" "$dir/bin/lib/lock_capacity.sh"
  chmod +x "$dir/bin/upgrade.sh" "$dir/bin/backup.sh"
  cat > "$dir/version.env" <<'EOF'
HINDSIGHT_VERSION=1.1.0
EOF
  cat > "$dir/base.env" <<'EOF'
HINDSIGHT_DB_USER=hindsight_user
HINDSIGHT_DB_NAME=hindsight_db
EOF
}

# make_fake_hs <dir> <live-needed> <live-busiest> <mlpt> <maxconn> <maxprep>
# -- answers the preflight's two live_lock_counts queries and
# lock_capacity_assess's three GUC reads; every OTHER call (pull/stop/ps/
# exec pg_dump/up/ready) just logs and succeeds, so if the preflight ever
# let control reach them in the refusal case, the log below would show it.
make_fake_hs() {
  dir="$1" needed="$2" busiest="$3" mlpt="$4" maxconn="$5" maxprep="$6"
  cat > "$dir/bin/hs" <<EOF
#!/bin/sh
echo "\$*" >> "$dir/hs.log"
case "\$1" in
  exec)
    shift
    case "\$*" in
      *"show max_locks_per_transaction"*) echo $mlpt ;;
      *"show max_connections"*) echo $maxconn ;;
      *"show max_prepared_transactions"*) echo $maxprep ;;
      *"relkind IN"*) echo $needed ;;
      *"i.indrelid"*) echo $busiest ;;
      *pg_dump*) echo "--"; echo "-- PostgreSQL database dump"; echo "--"; echo; printf '%s\n' '\restrict FAKEKEY00000000000000000000000000000000000000000000000000000'; echo; echo "SET statement_timeout = 0;"; echo "--"; echo "-- PostgreSQL database dump complete"; echo "--"; echo; printf '%s\n' '\unrestrict FAKEKEY00000000000000000000000000000000000000000000000000000' ;;
    esac
    exit 0 ;;
  pull) exit 0 ;;
  stop) exit 0 ;;
  ps) exit 0 ;;
  up) exit 0 ;;
  ready) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$dir/bin/hs"
}

# ============================================================================
# 1. The live catalog already exceeds the threshold at the current
#    max_locks_per_transaction: needed=3065, busiest=2902 (the real
#    incident's own counted shape), mlpt=64, maxconn=100, maxprep=0 ->
#    capacity=6400, threshold=3200, required=5967 > 3200 -- must REFUSE,
#    and must do so BEFORE 'hs pull' or 'hs stop' ever run.
# ============================================================================
T1="$(mktemp -d)"
trap 'rm -rf "$T1"' EXIT
setup_common "$T1"
: > "$T1/hs.log"
make_fake_hs "$T1" 3065 2902 64 100 0

cd "$T1"
set +e
out1="$(PATH="$T1/bin:$PATH" ./bin/upgrade.sh --yes 1.1.1 </dev/null 2>&1)"
rc1=$?
set -e
cd "$HERE"

[ "$rc1" -eq 4 ] || { echo "$out1"; echo "FAIL: expected upgrade.sh to refuse (exit 4 -- nothing touched, distinct from the 2/3 recovery-outcome codes) when the live catalog already exceeds the threshold, got $rc1"; exit 1; }
printf '%s\n' "$out1" | grep -qi "max_locks_per_transaction" || { echo "$out1"; echo "FAIL: refusal message does not name max_locks_per_transaction"; exit 1; }
grep -qE '^pull( |$)' "$T1/hs.log" && { echo "FAIL: 'hs pull' was called -- the preflight must refuse before touching anything:"; cat "$T1/hs.log"; exit 1; }
grep -qE '^stop( |$)' "$T1/hs.log" && { echo "FAIL: 'hs stop' was called -- the preflight must refuse before touching anything:"; cat "$T1/hs.log"; exit 1; }
grep -q '^HINDSIGHT_VERSION=1.1.0$' "$T1/version.env" || { echo "FAIL: version.env must be unchanged"; exit 1; }

rm -rf "$T1"
trap - EXIT
echo "ok - upgrade.sh refuses on an over-capacity live catalog before pulling or stopping anything"

# ============================================================================
# 2. The SAME live catalog shape at the fixed config (mlpt=1024) must
#    PASS the preflight and go on to actually pull/stop/etc.
# ============================================================================
T2="$(mktemp -d)"
trap 'rm -rf "$T2"' EXIT
setup_common "$T2"
: > "$T2/hs.log"
make_fake_hs "$T2" 3065 2902 1024 100 0

cd "$T2"
if ! out2="$(PATH="$T2/bin:$PATH" ./bin/upgrade.sh --yes 1.1.1 </dev/null 2>&1)"; then
  echo "$out2"
  echo "FAIL: expected upgrade.sh to pass the preflight at mlpt=1024 and succeed"
  exit 1
fi
cd "$HERE"
grep -qE '^pull( |$)' "$T2/hs.log" || { echo "FAIL: 'hs pull' was never called -- the preflight should have passed:"; cat "$T2/hs.log"; exit 1; }
rm -rf "$T2"
trap - EXIT
echo "ok - the same live catalog shape passes the preflight at a sufficient max_locks_per_transaction and proceeds"

# ============================================================================
# 3. An empty/freshly-initialized database (live_needed=0) must also pass
#    -- lock_capacity_assess is never even called when there's nothing to
#    assess (no GUC reads needed), confirmed by never answering 'show
#    max_locks_per_transaction' et al in this fake and still succeeding.
# ============================================================================
T3="$(mktemp -d)"
trap 'rm -rf "$T3"' EXIT
setup_common "$T3"
: > "$T3/hs.log"
make_fake_hs "$T3" 0 0 64 100 0

cd "$T3"
if ! out3="$(PATH="$T3/bin:$PATH" ./bin/upgrade.sh --yes 1.1.1 </dev/null 2>&1)"; then
  echo "$out3"
  echo "FAIL: expected upgrade.sh to pass the preflight when the live catalog is empty"
  exit 1
fi
cd "$HERE"
rm -rf "$T3"
trap - EXIT
echo "ok - an empty live catalog (needed=0) skips the GUC-dependent assessment entirely and proceeds"

# ============================================================================
# 4. The preflight itself cannot read the live catalog (the object-count
#    query returns garbage/empty) -- must refuse with the SAME exit 4 as
#    an over-capacity refusal (nothing touched either way), not a bare
#    exit 1 indistinguishable from any other failure.
# ============================================================================
T4="$(mktemp -d)"
trap 'rm -rf "$T4"' EXIT
setup_common "$T4"
: > "$T4/hs.log"
make_fake_hs "$T4" "" 0 64 100 0

cd "$T4"
set +e
out4="$(PATH="$T4/bin:$PATH" ./bin/upgrade.sh --yes 1.1.1 </dev/null 2>&1)"
rc4=$?
set -e
cd "$HERE"

[ "$rc4" -eq 4 ] || { echo "$out4"; echo "FAIL: expected upgrade.sh to exit 4 when the live object count cannot be read, got $rc4"; exit 1; }
printf '%s\n' "$out4" | grep -qi "ERROR: could not read the live object count" || { echo "$out4"; echo "FAIL: unreadable-catalog refusal message missing"; exit 1; }
grep -qE '^pull( |$)' "$T4/hs.log" && { echo "FAIL: 'hs pull' was called -- an unreadable catalog must refuse before touching anything:"; cat "$T4/hs.log"; exit 1; }
grep -qE '^stop( |$)' "$T4/hs.log" && { echo "FAIL: 'hs stop' was called -- an unreadable catalog must refuse before touching anything:"; cat "$T4/hs.log"; exit 1; }
grep -q '^HINDSIGHT_VERSION=1.1.0$' "$T4/version.env" || { echo "FAIL: version.env must be unchanged"; exit 1; }

rm -rf "$T4"
trap - EXIT
echo "ok - upgrade.sh exits 4 (not a bare 1) when the preflight cannot read the live catalog, before pulling or stopping anything"

# ============================================================================
# 5. 'hs exec' prints a VALID-LOOKING number on stdout but the command
#    itself exits nonzero (e.g. a mid-restart docker/psql that still
#    flushed buffered output before dying). The pipe into `tr` must not
#    hide that exit code behind a digit-format check that would otherwise
#    accept it as a real reading.
# ============================================================================
T5="$(mktemp -d)"
trap 'rm -rf "$T5"' EXIT
setup_common "$T5"
: > "$T5/hs.log"
cat > "$T5/bin/hs" <<EOF
#!/bin/sh
echo "\$*" >> "$T5/hs.log"
case "\$1" in
  exec)
    shift
    case "\$*" in
      *"relkind IN"*) echo 3065; exit 1 ;;
      *"i.indrelid"*) echo 2902 ;;
      *"show max_locks_per_transaction"*) echo 64 ;;
      *"show max_connections"*) echo 100 ;;
      *"show max_prepared_transactions"*) echo 0 ;;
    esac
    exit 0 ;;
  pull) exit 0 ;;
  stop) exit 0 ;;
  ps) exit 0 ;;
  up) exit 0 ;;
  ready) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$T5/bin/hs"

cd "$T5"
set +e
out5="$(PATH="$T5/bin:$PATH" ./bin/upgrade.sh --yes 1.1.1 </dev/null 2>&1)"
rc5=$?
set -e
cd "$HERE"

[ "$rc5" -eq 4 ] || { echo "$out5"; echo "FAIL: expected upgrade.sh to exit 4 when 'hs exec' exits nonzero despite printing a valid-looking number, got $rc5"; exit 1; }
printf '%s\n' "$out5" | grep -qi "hs exec exited 1" || { echo "$out5"; echo "FAIL: refusal message does not name the nonzero hs exec exit code"; exit 1; }
grep -qE '^pull( |$)' "$T5/hs.log" && { echo "FAIL: 'hs pull' was called despite the unreadable (nonzero-exit) catalog read:"; cat "$T5/hs.log"; exit 1; }
grep -q '^HINDSIGHT_VERSION=1.1.0$' "$T5/version.env" || { echo "FAIL: version.env must be unchanged"; exit 1; }

rm -rf "$T5"
trap - EXIT
echo "ok - upgrade.sh exits 4 when 'hs exec' exits nonzero even though it printed a valid-looking number"

# ============================================================================
# 6. 'hs exec' HANGS (and ignores SIGTERM, like a stuck docker exec) during
#    the live-catalog read. With the read timeout and its kill-after both
#    overridden to be short, the preflight must still exit 4 promptly
#    instead of hanging the whole upgrade forever, and the hung child must
#    actually be gone afterward (via the `-k` KILL, since it ignores TERM).
# ============================================================================
T6="$(mktemp -d)"
trap 'rm -rf "$T6"' EXIT
setup_common "$T6"
: > "$T6/hs.log"
cat > "$T6/bin/hs" <<EOF
#!/bin/sh
echo "\$*" >> "$T6/hs.log"
case "\$1" in
  exec)
    shift
    case "\$*" in
      *"relkind IN"*)
        echo \$\$ > "$T6/hang.pid"
        trap '' TERM
        exec sleep 999999 ;;
      *"i.indrelid"*) echo 2902 ;;
      *"show max_locks_per_transaction"*) echo 64 ;;
      *"show max_connections"*) echo 100 ;;
      *"show max_prepared_transactions"*) echo 0 ;;
    esac
    exit 0 ;;
  pull) exit 0 ;;
  stop) exit 0 ;;
  ps) exit 0 ;;
  up) exit 0 ;;
  ready) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$T6/bin/hs"

cd "$T6"
set +e
out6="$(PATH="$T6/bin:$PATH" HINDSIGHT_LOCK_CAPACITY_READ_TIMEOUT=1 HINDSIGHT_LOCK_CAPACITY_READ_KILL_AFTER=1 timeout 15 ./bin/upgrade.sh --yes 1.1.1 </dev/null 2>&1)"
rc6=$?
set -e
cd "$HERE"

[ "$rc6" -eq 4 ] || { echo "$out6"; echo "FAIL: expected upgrade.sh to exit 4 when the live-catalog read hangs, got $rc6 (124 would mean our own test harness timeout fired -- the preflight never returned at all)"; exit 1; }
printf '%s\n' "$out6" | grep -qi "exceeded 1s" || { echo "$out6"; echo "FAIL: refusal message does not mention the read timeout"; exit 1; }
[ -f "$T6/hang.pid" ] || { echo "FAIL: the hanging read was never reached"; exit 1; }
hang_pid="$(cat "$T6/hang.pid")"
sleep 0.5
# A zombie ('Z', state field of `ps -o stat=`) means the KILL already
# landed and the process is dead, just not yet reaped by its parent --
# that is a normal, harmless race against this check, not a leftover.
# Still running (R/S/D/...) is the real "-k did not work" failure.
hang_state="$(ps -o stat= -p "$hang_pid" 2>/dev/null | tr -d '[:space:]')"
case "$hang_state" in
  '' | Z*) : ;;
  *)
    echo "FAIL: leftover hung process $hang_pid (state '$hang_state') still running after the read timeout -- the kill-after did not really stop it"
    kill -9 "$hang_pid" 2>/dev/null || true
    exit 1
    ;;
esac

rm -rf "$T6"
trap - EXIT
echo "ok - upgrade.sh exits 4 within a short overridden timeout when the live-catalog read hangs, and the TERM-ignoring child is actually killed"
