#!/bin/sh
# check_lock_capacity's busiest-table attribution must not break on a
# QUOTED index name containing a space: the previous sed-based parser
# (`s/^CREATE( UNIQUE)? INDEX [^ ]+ ON ([^ ]+).*/\2/p`) required the index
# name itself to be a single space-free token immediately followed by
# literal " ON " -- a quoted name like `"ix mu 1"` breaks that assumption
# (the embedded space falls INSIDE what the regex treats as the index-name
# token), so the whole line fails to match and is silently dropped from
# the per-table tally. If every index on the dump's busiest table uses
# such a name, busiest_table_count comes out near 0 instead of its real
# value -- which is exactly how a 3065-object dump with 2902 of them on
# one table could be WRONGLY ACCEPTED at max_locks_per_transaction=64:
# $required = $needed + 0 = 3065, comfortably under the 3200 threshold,
# even though the real busiest-table term should push it well over.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

LIVE_DB=hindsight_db

make_sandbox() {  # make_sandbox <dir> <mlpt> <maxconn> <maxprep>
  dir="$1" mlpt="$2" maxconn="$3" maxprep="$4"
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
  exec)
    shift
    case "\$*" in
      *"show max_locks_per_transaction"*) echo $mlpt ;;
      *"show max_connections"*) echo $maxconn ;;
      *"show max_prepared_transactions"*) echo $maxprep ;;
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
}

dump_header() {
  echo "--"
  echo "-- PostgreSQL database dump"
  echo "--"
  echo
  printf '%s\n' '\restrict FAKEKEY00000000000000000000000000000000000000000000000000000'
  echo
  echo "SET statement_timeout = 0;"
  echo "SET client_encoding = 'UTF8';"
}
dump_footer() {
  echo "--"
  echo "-- PostgreSQL database dump complete"
  echo "--"
  echo
  printf '%s\n' '\unrestrict FAKEKEY00000000000000000000000000000000000000000000000000000'
}

# make_incident_dump_quoted <dir> -- the exact same 3065-object shape as
# the real-incident fixture (33 tables, 2 sequences, 2969 indexes with
# 2902 of them on memory_units, 61 constraints) EXCEPT every one of
# memory_units' 2902 index names is quoted AND contains an embedded
# space, e.g. `"ix mu 1"` -- the specific shape that breaks the old
# sed-based parser's attribution.
make_incident_dump_quoted() {
  dir="$1"
  {
    dump_header
    echo "CREATE TABLE memory_units (id bigint);"
    i=0
    while [ "$i" -lt 2902 ]; do
      i=$((i + 1))
      echo "CREATE INDEX \"ix mu $i\" ON memory_units USING hnsw (embedding vector_cosine_ops) WHERE bank_id = $i;"
    done
    t=0
    while [ "$t" -lt 32 ]; do
      t=$((t + 1))
      echo "CREATE TABLE other_$t (id bigint);"
      if [ "$t" -le 3 ]; then per_table=3; else per_table=2; fi
      k=0
      while [ "$k" -lt "$per_table" ]; do
        k=$((k + 1))
        echo "CREATE INDEX ix_other_${t}_${k} ON other_$t USING btree (id);"
      done
    done
    echo "CREATE SEQUENCE seq_1;"
    echo "CREATE SEQUENCE seq_2;"
    c=0
    while [ "$c" -lt 61 ]; do
      c=$((c + 1))
      echo "ALTER TABLE ONLY other_$(( (c % 32) + 1 ))"
      echo "    ADD CONSTRAINT con_$c UNIQUE (id);"
    done
    dump_footer
  } > "$dir/fixture-dump.sql"
  gzip -c "$dir/fixture-dump.sql" > "$dir/fixture-dump.sql.gz"
}

run_drill() {  # run_drill <dir>
  dir="$1"
  ( cd "$dir" && ./bin/restore-db.sh --drill "$dir/fixture-dump.sql.gz" </dev/null 2>&1 )
}

T1="$(mktemp -d)"
trap 'rm -rf "$T1"' EXIT
make_sandbox "$T1" 64 100 0
make_incident_dump_quoted "$T1"

needed_count="$(gunzip -c "$T1/fixture-dump.sql.gz" | grep -c -E '^CREATE (TABLE|SEQUENCE|(UNIQUE )?INDEX)\b|^    ADD CONSTRAINT\b')"
[ "$needed_count" -eq 3065 ] || { echo "FAIL: test fixture is broken -- counted $needed_count objects, expected exactly 3065"; exit 1; }

if out="$(run_drill "$T1")"; then
  echo "FAIL: expected the quoted-space-name incident fixture (3065 objects, 2902 of them on one table via quoted names, 64, 100, 0) to be refused -- a quoted index name must not make the busiest-table term silently drop to 0"
  echo "$out"
  exit 1
fi
printf '%s\n' "$out" | grep -qi "max_locks_per_transaction" || { echo "FAIL: refusal message does not name max_locks_per_transaction:"; echo "$out"; exit 1; }
printf '%s\n' "$out" | grep -qE 'busiest single table alone needing ~2902' || { echo "FAIL: refusal message does not show the busiest table correctly attributed as ~2902 (quoted names must not be dropped from the tally):"; echo "$out"; exit 1; }

echo "ok - quoted, space-containing index names on the busiest table are still correctly attributed, so the known-failing config is refused"
