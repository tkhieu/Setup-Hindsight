#!/usr/bin/env bash
# Structural validation for a gzip'd pg_dump. Deliberately NOT a byte-size
# floor — a legitimately tiny database (a freshly-initialized Postgres
# cluster with no Hindsight schema applied yet, confirmed for real against
# the pinned pgvector/pg18 image: ~400 bytes gzipped) produces a genuinely
# small but COMPLETE dump.
#
# The pinned image's pg_dump is always 18.x, which always writes a
# \restrict <key> header and a matching \unrestrict <key> trailer (dump-
# locking feature, not data-dependent) — there is deliberately no fallback
# for a pre-18 dump format missing these: a bare "-- / marker / --" block
# with nothing else is also exactly what a 62-byte hand-crafted fake looks
# like, so without the restrict/unrestrict match there is nothing left
# that distinguishes a real dump from that. On top of the key match, the
# header must also show real pg_dump evidence (the "-- PostgreSQL database
# dump" banner and at least one "SET " statement) — a fake that only gets
# the \restrict/\unrestrict pair right still has to fake those too.
#
# Bounded memory regardless of dump size OR of how long any single line
# in it is (Hindsight stores attachments as BYTEA; pg_dump's escaped COPY
# format for one can legitimately be a single very long line): the header
# check reads only the first 64 KiB (`head -c`), the trailer check only
# the last 64 KiB (`tail -c`, which on a non-seekable pipe keeps a fixed-
# size trailing buffer and never grows with input size) — never the whole
# decompressed stream. `gzip -t` still validates the whole compressed
# stream's integrity, but that is gzip's own bounded streaming check, not
# ours.
assert_valid_pg_dump() {  # assert_valid_pg_dump <gzip-file>
  local f="$1" window=65536
  gzip -t "$f" 2>/dev/null || return 1

  # Header window. `head -c` stops reading once it has enough, which on a
  # dump bigger than $window makes the gunzip upstream of it exit via
  # SIGPIPE (expected, not a real failure — gzip -t above already proved
  # the compressed stream itself is intact) — `|| true` keeps that from
  # tripping this script's `set -e`.
  local head_blob header_key restrict_re
  head_blob="$(gunzip -c "$f" 2>/dev/null | head -c "$window")" || true

  # Checked with bash's own string/regex matching, not `printf | grep -q`:
  # grep -q can exit the moment it finds a match, before fully draining
  # printf's side of that pipe — printf then gets SIGPIPE, and under this
  # script's `set -o pipefail` that SIGPIPE (not a real failure) was
  # winning over grep's own success and failing the whole check. A real
  # dump's header is tens of KB (once it has a schema), comfortably over
  # the point where this was reproducible.
  case "$head_blob" in
    *'-- PostgreSQL database dump'*) ;;
    *) return 1 ;;
  esac
  # Leading synthetic newline so a SET/\restrict line at the very start of
  # the blob still matches "preceded by a newline" the same as one further
  # in — real dumps always have the banner first, so this is just to keep
  # the two cases from needing separate patterns.
  case $'\n'"$head_blob" in
    *$'\n''SET '*) ;;
    *) return 1 ;;
  esac
  restrict_re=$'\n''\\restrict ([A-Za-z0-9_-]+)'
  if [[ $'\n'"$head_blob" =~ $restrict_re ]]; then
    header_key="${BASH_REMATCH[1]}"
  else
    header_key=""
  fi
  [ -n "$header_key" ] || return 1

  # Trailer window, and the exact shape pg_dump 18.x writes:
  #   --
  #   -- PostgreSQL database dump complete
  #   --
  #   <blank>
  #   \unrestrict <key>
  # with <key> matching the header's \restrict <key>. `tail -c` reads the
  # whole stream (unlike `head -c`, it has to, to know where the end is)
  # but only ever retains the last $window bytes of it, so this stays
  # bounded no matter how large the dump or any one line in it is.
  gunzip -c "$f" 2>/dev/null | tail -c "$window" | awk -v key="$header_key" '
    { n++; buf[n] = $0 }
    END {
      last = n
      while (last > 0 && buf[last] == "") last--
      if (last < 5) { exit 1 }
      ok = (buf[last - 4] == "--") \
        && (buf[last - 3] == "-- PostgreSQL database dump complete") \
        && (buf[last - 2] == "--") \
        && (buf[last - 1] == "") \
        && (buf[last] == "\\unrestrict " key)
      exit (ok ? 0 : 1)
    }
  '
}

# Shared location for a full-size temporary dump file (bin/backup-r2.sh's 6h
# dump before upload, bin/restore-db.sh's fetched/local copy before trial
# import) -- NEVER bare `mktemp`/`/tmp`: on this fleet /tmp is a RAM-backed
# tmpfs with a per-user quota well under one compressed dump. Resolution
# order: an explicitly set TMPDIR wins; otherwise HINDSIGHT_BACKUP_TMPDIR;
# otherwise CONFIG_DIR/backups/tmp, which lives on the same disk-backed
# filesystem as CONFIG_DIR/backups itself (28GB free, confirmed on the
# server), not /tmp. Only that built-in default is ever auto-created: an
# EXPLICITLY set TMPDIR or HINDSIGHT_BACKUP_TMPDIR must already exist and
# be writable, or this fails loudly -- silently `mkdir -p`-ing whatever an
# operator or a systemd drop-in pointed TMPDIR at (a typo, a path on the
# wrong filesystem) is exactly the kind of silent fallback this change
# exists to remove.
DUMP_TMP_PREFIX="hindsight-dump"

dump_tmp_dir() {  # dump_tmp_dir <config-dir>
  local config_dir="$1" dir explicit=0
  if [ -n "${TMPDIR:-}" ]; then
    dir="$TMPDIR"
    explicit=1
  elif [ -n "${HINDSIGHT_BACKUP_TMPDIR:-}" ]; then
    dir="$HINDSIGHT_BACKUP_TMPDIR"
    explicit=1
  else
    dir="$config_dir/backups/tmp"
  fi
  if [ "$explicit" = 1 ]; then
    if [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
      echo "ERROR: dump temp directory '$dir' (from TMPDIR/HINDSIGHT_BACKUP_TMPDIR) does not exist or is not writable — create it first; an explicitly chosen directory is never created automatically." >&2
      return 1
    fi
  else
    mkdir -p "$dir" 2>/dev/null
    if [ ! -d "$dir" ] || [ ! -w "$dir" ]; then
      echo "ERROR: dump temp directory '$dir' is missing or not writable." >&2
      return 1
    fi
  fi
  printf '%s\n' "$dir"
}

# A stable, COLLISION-RESISTANT identifier for THIS checkout, derived from
# CONFIG_DIR. The ops lock (bin/lib/lock.sh) is per checkout
# (CONFIG_DIR/.ops.lock), but the dump-tmp DIRECTORY can be shared across
# checkouts (an operator can point two checkouts' TMPDIR/
# HINDSIGHT_BACKUP_TMPDIR at the same place, e.g. /var/tmp) -- so "this
# checkout's lock is free" does NOT by itself mean "any hindsight-dump.*
# file in this directory is safe to delete": it could be a SECOND
# checkout's still-active dump. Folding this id into the filename itself
# (both when creating it and when sweeping) means the sweep can only ever
# match names this exact checkout produced -- PROVIDED the id itself does
# not collide between two different checkouts. A 32-bit `cksum` was used
# here previously and does collide in practice (confirmed: two distinct,
# plausible checkout paths, '/home/ops/checkouts/hindsight-718169249' and
# '/home/ops/checkouts/hindsight-795713693', both cksum to 1997184678,
# with real-world fallout -- one checkout's sweep deleting another's
# active dump) -- sha256 (256 bits kept in full) makes that practically
# impossible. Fails loudly, never falls back to an empty/weak id, if no
# sha256 tool is present (sha256sum and shasum are both standard on
# Ubuntu and on every host these scripts run or are tested on).
dump_tmp_checkout_id() {  # dump_tmp_checkout_id <config-dir>
  local config_dir="$1" id
  if command -v sha256sum >/dev/null 2>&1; then
    id="$(printf '%s' "$config_dir" | sha256sum | cut -d' ' -f1)"
  elif command -v shasum >/dev/null 2>&1; then
    id="$(printf '%s' "$config_dir" | shasum -a 256 | cut -d' ' -f1)"
  else
    echo "ERROR: neither sha256sum nor shasum is available -- cannot derive a collision-resistant checkout identifier for '$config_dir'" >&2
    return 1
  fi
  [ -n "$id" ] || { echo "ERROR: could not compute a checkout identifier for '$config_dir'" >&2; return 1; }
  printf '%s' "$id"
}

# The exact name prefix used BOTH to create a dump file's name (via
# dump_tmp_mktemp_template below) and to limit sweep_stale_dump_tmp to
# files this exact checkout created -- never just "this user" or "looks
# like ours". Propagates dump_tmp_checkout_id's failure instead of
# printing it and silently continuing with an empty id.
dump_tmp_name_prefix() {  # dump_tmp_name_prefix <config-dir>
  local config_dir="$1" id
  id="$(dump_tmp_checkout_id "$config_dir")" || return 1
  printf '%s.%s' "$DUMP_TMP_PREFIX" "$id"
}

# Single source of truth for the generated dump file's exact name shape:
# <prefix>.<DUMP_TMP_MKTEMP_X, filled in by mktemp(1) with random
# characters>.sql.gz. dump_tmp_mktemp_template gives mktemp its template;
# sweep_stale_dump_tmp's glob below is built from the SAME
# DUMP_TMP_MKTEMP_X (one literal '?' per 'X') so it only ever matches a
# real generated dump file -- never e.g. a same-prefixed but differently-
# shaped file like "<prefix>.notes".
DUMP_TMP_MKTEMP_X="XXXXXX"

dump_tmp_mktemp_template() {  # dump_tmp_mktemp_template <dir> <prefix>
  printf '%s/%s.%s.sql.gz' "$1" "$2" "$DUMP_TMP_MKTEMP_X"
}

# Removes leftover dump temp files a PREVIOUS run of THIS checkout could
# not clean up after itself (the only way that happens is SIGKILL, which
# can't be trapped -- every signal these scripts DO trap removes its own
# file before exiting). Callers run this right after acquire_ops_lock, so
# no other run of the SAME checkout can be using the directory
# concurrently -- but a directory shared with another checkout, or a
# second checkout's lock, is a different lock entirely, hence the
# checkout-specific <name-prefix> (see dump_tmp_name_prefix above), not
# just this process's own lock.
#
# Two name shapes are swept, both covered by the SAME per-file safety
# checks below:
#   1. <prefix>.XXXXXX.sql.gz            -- the dump file itself
#   2. <prefix>.XXXXXX.sql.gz.*.partial  -- rclone's own temp file for
#      bin/restore-db.sh's R2 fetch (`rclone copyto r2:... $TMP`). Confirmed
#      empirically against the pinned build (rclone-current-linux-*, per
#      bin/install-systemd.sh; verified on v1.76.1): rclone's local backend
#      never writes the destination in place -- it writes a SEPARATE file
#      named "$TMP.<8-char-suffix>.partial" (mode 644, or whatever the
#      fetching process's umask yields, regardless of $TMP's own
#      pre-existing mode) alongside $TMP, then renames that OVER $TMP on
#      success. A SIGKILL mid-fetch can leave this ".partial" sibling
#      behind -- same as $TMP itself, it doesn't match the OLD sweep's
#      exact-shape glob (the trailing ".partial" and its random suffix
#      aren't part of dump_tmp_mktemp_template's shape), so it was never a
#      sweep candidate before this. The suffix's exact length/charset is
#      rclone-version behavior, not a documented contract, so it's matched
#      with a plain `*` here rather than a fixed-width class -- still
#      scoped tightly by the exact <prefix>.XXXXXX.sql.gz prefix on one
#      side and the literal ".partial" suffix (plus the same
#      regular-file/own-user checks) on the other.
#
# The ONE place that decides a candidate path is safe to remove, shared by
# sweep_stale_dump_tmp below (a glob of possibly many stale files from a
# PREVIOUS run) and bin/restore-db.sh's own cleanup of rclone's ".partial"
# sibling for the CURRENT run's $TMP (previously its own separate, looser
# `rm -f` with none of these checks) -- both now apply the exact same
# rules instead of one path trusting the glob alone. Never follows a
# symlink, never touches anything that is not a plain regular file, never
# touches a file this user does not own, and a failed `rm` only warns
# (never aborts the caller under `set -e`). An empty glob match (the
# caller's `for` loop iterating over its own unexpanded pattern string, or
# any other path that simply doesn't exist) is silently a no-op, not an
# error. Always returns 0.
safe_rm_dump_file() {  # safe_rm_dump_file <path>
  local f="$1"
  # `-L` alongside `-e` so a dangling symlink (which fails `-e`) is still
  # recognized as a real directory entry, not silently treated as "no such
  # path", right before the next check skips it anyway for being a
  # symlink.
  [ -e "$f" ] || [ -L "$f" ] || return 0
  if [ -L "$f" ] || [ ! -f "$f" ]; then
    return 0
  fi
  [ -O "$f" ] || return 0
  rm -f -- "$f" || echo "WARNING: could not remove stale dump temp file '$f'" >&2
  return 0
}

# Deliberately the narrowest possible blast radius, and deliberately never
# lets a skip or a single failure abort the caller: only inside the given
# directory (never backups/ itself); only names matching this checkout's
# exact prefix AND one of the two shapes above -- e.g. a same-prefixed
# "<prefix>.notes" file is never a candidate, because its tail isn't
# either shape; everything else about whether one specific candidate is
# actually safe to remove is safe_rm_dump_file's call, not this function's
# own. This function always returns 0.
sweep_stale_dump_tmp() {  # sweep_stale_dump_tmp <dir> <name-prefix>
  local dir="$1" prefix="$2" glob_x f
  [ -d "$dir" ] || return 0
  glob_x="$(printf '%s' "$DUMP_TMP_MKTEMP_X" | sed 's/./?/g')"
  # "$dir/$prefix" quoted (dir/prefix can contain nothing glob-relevant,
  # but quoting is still correct practice) -- $glob_x and the trailing
  # `*` are deliberately left UNQUOTED: they are nothing but literal '?'/
  # '*' pathname-expansion characters, and quoting them would suppress
  # the very expansion this loop depends on, silently turning every
  # iteration into "no file is named exactly this literal pattern" and
  # sweeping nothing at all.
  # shellcheck disable=SC2231  # intentional unquoted glob, see comment above
  for f in "$dir/$prefix".$glob_x.sql.gz "$dir/$prefix".$glob_x.sql.gz.*.partial; do
    safe_rm_dump_file "$f"
  done
  return 0
}

# count_dump_lock_objects <dump-file> -- prints exactly two lines on
# success (NEEDED then BUSIEST, both non-negative integers) and returns 0;
# on ANY decompression or parse failure, prints an error to stderr and
# returns 1 instead -- never silently prints something that could be read
# as "0 objects, ok" for a stream this could not actually read all the way
# through, which is exactly the failure mode that would otherwise let a
# corrupt/truncated dump skip this check entirely.
#
# A single streaming pass (awk) over the WHOLE decompressed dump, memory
# bounded by the number of DISTINCT tables that have at least one index,
# never by dump size or by how long any one line is: every byte of a
# `COPY ... FROM stdin;` block's data (up to its own `\.` terminator) and
# every dollar-quoted function/procedure/DO body (up to its OWN matching
# `$tag$`/`$$` terminator -- pg_dump always closes what it opened with the
# identical tag) is skipped outright, never evaluated against the
# DDL/COPY patterns below -- so a free-text data row or a function body
# that happens to CONTAIN text shaped like `CREATE INDEX ...` or
# `COPY ... FROM stdin;` is never counted as one. Hindsight stores
# arbitrary free text in memory_units, so this is reachable, not
# theoretical.
#
# A dollar-quote OPENING tag is only ever looked for on a line belonging
# to a statement that can actually carry one -- CREATE [OR REPLACE]
# FUNCTION/PROCEDURE or DO -- never on an arbitrary line. Without that
# restriction, a line like a CREATE INDEX's own WHERE/DEFAULT expression
# containing a literal "$$" inside an ordinary single-quoted string (e.g.
# `WHERE (bank = 'x$$y'::text)`) would be misread as OPENING a dollar-
# quoted block, silently swallowing every statement after it as "inside
# the body" until some unrelated line happened to contain the same "$$"
# again -- a real, reproduced under-count, not theoretical (the live
# schema has 241 real function bodies, so this path is exercised often).
#
# The table an index belongs to is found by walking its CREATE INDEX line
# character-by-character from the start -- CREATE, optional UNIQUE,
# INDEX, the index name, ON, optional ONLY, then the table name -- never
# by a regex assuming the index name has no embedded space and ends at the
# first one. Confirmed against a REAL pg_dump (pgvector/pgvector:pg18,
# 2026-12-30) of a schema built to exercise exactly this: a quoted index
# name containing a space, a schema name containing a space, a table name
# with embedded doubled double-quotes, and a partitioned table (pg_dump
# really does emit `CREATE INDEX idx ON ONLY schema.parent ...` for one) --
# every one of those is attributed to the correct table, not to "ONLY" or
# to a truncated fragment of a quoted name.
count_dump_lock_objects() {  # count_dump_lock_objects <dump-file>
  local dump="$1" out rc
  # `set -o pipefail` inside this command substitution's OWN subshell (it
  # never leaks to the caller) makes $? below reflect gunzip's exit code
  # too, not just awk's -- without it, a failed gunzip piped into an awk
  # that still exits 0 on the resulting empty input would be invisible to
  # a caller that hasn't separately turned pipefail on for itself, which
  # is exactly the "silently becomes 0 objects, ok" failure mode this
  # function exists to avoid.
  out="$(set -o pipefail; gunzip -c "$dump" 2>/dev/null | awk '
    BEGIN { needed = 0; in_copy = 0; dollartag = ""; can_dollarquote = 0 }

    function parse_ident(line, start,    i, n, ch, out) {
      n = length(line)
      i = start
      while (i <= n && substr(line, i, 1) == " ") i++
      out = ""
      while (i <= n) {
        ch = substr(line, i, 1)
        if (ch == "\"") {
          out = out ch
          i++
          while (i <= n) {
            ch = substr(line, i, 1)
            out = out ch
            i++
            if (ch == "\"") {
              if (substr(line, i, 1) == "\"") {
                out = out "\""
                i++
                continue
              } else {
                break
              }
            }
          }
        } else if (ch == ".") {
          out = out ch
          i++
        } else if (ch ~ /[A-Za-z0-9_$]/) {
          out = out ch
          i++
        } else {
          break
        }
      }
      return out
    }

    function extract_index_table(line,    i, tag) {
      i = 8
      if (substr(line, i, 7) == "UNIQUE ") i += 7
      if (substr(line, i, 6) != "INDEX ") return ""
      i += 6
      tag = parse_ident(line, i)
      if (tag == "") return ""
      i += length(tag)
      while (substr(line, i, 1) == " ") i++
      if (substr(line, i, 3) != "ON ") return ""
      i += 3
      while (substr(line, i, 1) == " ") i++
      if (substr(line, i, 5) == "ONLY ") {
        i += 5
        while (substr(line, i, 1) == " ") i++
      }
      tag = parse_ident(line, i)
      return tag
    }

    {
      line = $0

      if (in_copy) {
        if (line == "\\.") in_copy = 0
        next
      }
      if (dollartag != "") {
        if (index(line, dollartag) > 0) { dollartag = ""; can_dollarquote = 0 }
        next
      }

      # Dollar-quote tags are only recognised on a line belonging to a
      # statement that can actually CARRY a dollar-quoted body (CREATE
      # [OR REPLACE] FUNCTION/PROCEDURE, DO) -- never on an arbitrary
      # line like a CREATE INDEX whose WHERE/DEFAULT expression merely
      # contains a literal "$$" inside a single-quoted string (e.g.
      # `WHERE (bank = '"'"'x$$y'"'"'::text)`), which would otherwise be
      # misread as OPENING a dollar-quoted block and silently swallow
      # every statement after it until an unrelated "$$" happened to
      # close it. can_dollarquote stays set across the (possibly
      # multi-line) function/procedure/DO header until either a real
      # dollar-quoted body opens (cleared when it later closes, above)
      # or the statement ends with a bare `;` without ever opening one
      # (a body-less C-language function, or a single-line statement).
      if (!can_dollarquote && line ~ /^(CREATE( OR REPLACE)? (FUNCTION|PROCEDURE) |DO )/) {
        can_dollarquote = 1
      }
      if (can_dollarquote) {
        if (match(line, /\$[A-Za-z_][A-Za-z0-9_]*\$|\$\$/)) {
          tagtxt = substr(line, RSTART, RLENGTH)
          cnt = 0
          rest = line
          while ((p = index(rest, tagtxt)) > 0) {
            cnt++
            rest = substr(rest, p + length(tagtxt))
          }
          if (cnt % 2 == 1) {
            dollartag = tagtxt
            next
          }
        }
        if (line ~ /;[ \t]*$/) can_dollarquote = 0
      }

      if (line ~ /^COPY .*FROM stdin;$/) {
        in_copy = 1
        next
      }

      if (line ~ /^CREATE TABLE /) { needed++; next }
      if (line ~ /^CREATE SEQUENCE /) { needed++; next }
      if (line ~ /^    ADD CONSTRAINT /) { needed++; next }
      if (line ~ /^CREATE INDEX /) {
        needed++
        t = extract_index_table(line)
        if (t != "") tbl[t]++
        next
      }
      if (line ~ /^CREATE UNIQUE INDEX /) {
        needed++
        t = extract_index_table(line)
        if (t != "") tbl[t]++
        next
      }
    }

    END {
      busiest = 0
      for (k in tbl) if (tbl[k] > busiest) busiest = tbl[k]
      print needed
      print busiest
    }
  ')" || rc=$?
  if [ "${rc:-0}" -ne 0 ]; then
    echo "ERROR: could not decompress/parse '$dump' to estimate lock-table usage (gunzip/awk pipeline exited $rc) -- refusing rather than silently treating this as zero objects needed" >&2
    return 1
  fi
  printf '%s\n' "$out"
}
