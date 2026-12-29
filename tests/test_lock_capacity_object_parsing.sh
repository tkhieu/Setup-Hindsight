#!/bin/sh
# Direct, fast unit coverage of bin/lib/dump.sh's count_dump_lock_objects --
# the single-pass awk parser that replaced the old grep/sed/sort/uniq
# pipeline. Each case below is a shape the old pipeline got wrong:
#
#   A. a doubled-double-quote inside a quoted table name (`"a""b"`) must
#      stay ONE identifier, not be split or truncated at the inner quote.
#   B. `ON ONLY <table>` (a real partitioned-table index) must attribute
#      the index to the real table, not to the literal token "ONLY".
#   C. a schema-qualified name where the SCHEMA itself is quoted and
#      contains a space (`"my schema".t`) must still group every index on
#      that table under one key.
#   D. a COPY data block whose free-text row starts with text that looks
#      exactly like DDL ("CREATE INDEX ...", "COPY ... FROM stdin;") must
#      never be counted -- Hindsight stores arbitrary free text in
#      memory_units, so this is reachable, not theoretical.
#   E. a decompression/parse failure (corrupt gzip bytes) must return
#      nonzero and print nothing a caller could read as "0 objects, ok".
#
# (The sixth required shape -- a quoted INDEX name containing a space --
# has its own end-to-end regression test, test_restore_lock_capacity_
# quoted_names.sh, since that is the one directly responsible for the
# real "3065 objects wrongly accepted at 64" incident shape.)
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
SS="$(cd "$HERE/.." && pwd)/server-setup"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

# count_dump_lock_objects uses bash's PIPESTATUS array (to see gunzip's own
# exit code even when the caller hasn't turned on pipefail itself), so it
# must be invoked under bash, not this file's own /bin/sh -- the same
# pattern test_dump_validator.sh already uses for assert_valid_pg_dump.
assert_counts() {  # assert_counts <label> <dump-path> <expected-needed> <expected-busiest>
  label="$1" dump="$2" want_needed="$3" want_busiest="$4"
  if ! out="$(bash -c ". '$SS/bin/lib/dump.sh'; count_dump_lock_objects '$dump'")"; then
    echo "FAIL [$label]: count_dump_lock_objects returned nonzero unexpectedly"
    exit 1
  fi
  got_needed="$(printf '%s\n' "$out" | sed -n '1p')"
  got_busiest="$(printf '%s\n' "$out" | sed -n '2p')"
  [ "$got_needed" = "$want_needed" ] || { echo "FAIL [$label]: needed=$got_needed, want $want_needed"; exit 1; }
  [ "$got_busiest" = "$want_busiest" ] || { echo "FAIL [$label]: busiest=$got_busiest, want $want_busiest"; exit 1; }
  echo "ok - $label (needed=$got_needed, busiest=$got_busiest)"
}

# ============================================================================
# A. Doubled double-quotes inside a quoted table name: "a""b" is ONE
#    identifier (a literal " in the real name), shared by two indexes.
# ============================================================================
{
  echo 'CREATE TABLE "a""b" (id bigint);'
  echo 'CREATE INDEX ix1 ON "a""b" USING btree (id);'
  echo 'CREATE INDEX ix2 ON "a""b" USING btree (id);'
} > "$T/a.sql"
gzip -c "$T/a.sql" > "$T/a.sql.gz"
# needed = 1 table + 2 indexes = 3; busiest = 2 (both indexes grouped under
# the SAME doubled-quote identifier, not split into two different keys).
assert_counts "doubled double-quotes in a table name stay one identifier" "$T/a.sql.gz" 3 2

# ============================================================================
# B. ON ONLY <table> (partitioned-table index) attributes to the real
#    table, not to the literal token "ONLY".
# ============================================================================
{
  echo 'CREATE TABLE parent (id bigint) PARTITION BY RANGE (id);'
  echo 'CREATE INDEX ix_p1 ON ONLY parent USING btree (id);'
  echo 'CREATE INDEX ix_p2 ON ONLY parent USING btree (id);'
} > "$T/b.sql"
gzip -c "$T/b.sql" > "$T/b.sql.gz"
# needed = 1 table + 2 indexes = 3; busiest = 2, both under "parent".
assert_counts "ON ONLY <table> attributes to the real table, not 'ONLY'" "$T/b.sql.gz" 3 2

# ============================================================================
# C. Schema-qualified name where the schema itself is quoted and contains
#    a space: every index on it groups under the SAME key.
# ============================================================================
{
  echo 'CREATE TABLE "my schema".t (id bigint);'
  echo 'CREATE INDEX ix1 ON "my schema".t USING btree (id);'
  echo 'CREATE INDEX ix2 ON "my schema".t USING btree (id);'
  echo 'CREATE INDEX ix3 ON "my schema".t USING btree (id);'
} > "$T/c.sql"
gzip -c "$T/c.sql" > "$T/c.sql.gz"
# needed = 1 table + 3 indexes = 4; busiest = 3, all three under one key.
assert_counts "a quoted, space-containing schema name still groups as one table" "$T/c.sql.gz" 4 3

# ============================================================================
# D. A COPY data block containing a free-text row that reads exactly like
#    DDL must never be counted -- it's DATA, not a statement.
# ============================================================================
{
  echo 'CREATE TABLE memory_units (id bigint, body text);'
  echo "COPY memory_units (id, body) FROM stdin;"
  echo '1	CREATE INDEX evil ON memory_units USING btree (id);'
  echo '2	COPY other_table (id) FROM stdin;'
  echo '\.'
  echo 'CREATE TABLE other_table (id bigint);'
} > "$T/d.sql"
gzip -c "$T/d.sql" > "$T/d.sql.gz"
# needed = 2 tables only (memory_units, other_table); the two fake DDL-
# shaped rows inside the COPY block must be skipped entirely; busiest = 0
# (no real index anywhere in this fixture).
assert_counts "SQL-looking text inside a COPY data block is never counted" "$T/d.sql.gz" 2 0

# ============================================================================
# E. A decompression/parse failure must return nonzero and print nothing
#    readable as "0 objects, ok" -- not even an empty/zero result.
# ============================================================================
printf 'this is not valid gzip data at all' > "$T/corrupt.sql.gz"
if out_e="$(bash -c ". '$SS/bin/lib/dump.sh'; count_dump_lock_objects '$T/corrupt.sql.gz'" 2>/dev/null)"; then
  echo "FAIL [corrupt gzip]: count_dump_lock_objects returned 0 (success) for unreadable input -- got: $out_e"
  exit 1
fi
echo "ok - a gunzip/parse failure returns nonzero rather than silently reading as zero objects"

# ============================================================================
# F. A literal "$$" inside an ORDINARY single-quoted string on a CREATE
#    INDEX line (not a function/procedure/DO statement) must never be
#    read as opening a dollar-quoted body -- it previously swallowed
#    every statement after it as "inside the body" until an unrelated
#    line happened to contain "$$" again.
# ============================================================================
{
  echo "CREATE TABLE public.t (id bigint);"
  echo "CREATE INDEX a ON public.t USING btree (id) WHERE (bank = 'x\$\$y'::text);"
  echo "CREATE INDEX b ON public.t USING btree (id);"
  echo "CREATE INDEX c ON public.t USING btree (id);"
  echo "CREATE INDEX d ON public.t USING btree (id);"
  echo "CREATE INDEX e ON public.t USING btree (id);"
  echo "CREATE INDEX f ON public.t USING btree (id);"
} > "$T/f.sql"
gzip -c "$T/f.sql" > "$T/f.sql.gz"
# needed = 1 table + 6 indexes = 7; busiest = 6, all on public.t.
assert_counts "a literal \$\$ inside a single-quoted CREATE INDEX literal never opens a dollar-quoted body" "$T/f.sql.gz" 7 6

# ============================================================================
# G. A real, named-tag ($func$) dollar-quoted function body: a column-0
#    line inside it that reads exactly like "CREATE INDEX ..." must still
#    be skipped, the closing tag followed by OTHER TEXT on the same line
#    must still be recognised, and real CREATE INDEX statements AFTER the
#    function must still be counted (the live schema has 241 real
#    function bodies, so this path is exercised often, not theoretical).
# ============================================================================
{
  echo "CREATE TABLE t2 (id bigint);"
  echo "CREATE FUNCTION public.f(a integer) RETURNS integer"
  echo "    LANGUAGE plpgsql"
  echo "    AS \$func\$"
  echo "BEGIN"
  echo "CREATE INDEX evil ON t2 USING btree (id);"
  echo "    RETURN a;"
  echo "END;"
  echo "\$func\$ LANGUAGE plpgsql IMMUTABLE;"
  echo "CREATE INDEX real1 ON t2 USING btree (id);"
  echo "CREATE INDEX real2 ON t2 USING btree (id);"
} > "$T/g.sql"
gzip -c "$T/g.sql" > "$T/g.sql.gz"
# needed = 1 table + 2 real indexes = 3 (the function itself and the fake
# column-0 "CREATE INDEX evil" inside its body are never counted);
# busiest = 2, both real indexes on t2.
assert_counts "a real function body's fake column-0 CREATE INDEX is skipped; a same-line closing tag with trailing text still closes it" "$T/g.sql.gz" 3 2

# ============================================================================
# H. Regression check: a bare $$ (untagged) dollar-quoted function body
#    still opens and closes correctly under the new can_dollarquote gate.
# ============================================================================
{
  echo "CREATE TABLE t3 (id bigint);"
  echo "CREATE FUNCTION public.g() RETURNS void LANGUAGE plpgsql AS \$\$"
  echo "BEGIN"
  echo "    PERFORM 1;"
  echo "END;"
  echo "\$\$;"
  echo "CREATE INDEX ix_t3 ON t3 USING btree (id);"
} > "$T/h.sql"
gzip -c "$T/h.sql" > "$T/h.sql.gz"
assert_counts "a bare \$\$ dollar-quoted function body still opens and closes correctly" "$T/h.sql.gz" 2 1

echo "ok"
