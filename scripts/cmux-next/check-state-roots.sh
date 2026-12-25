#!/usr/bin/env bash
# STATE-ROOTS ratchet (per-build isolation S7, cx-is1kf.8;
# .cmux-scratch DESIGN section 2: "a lint refuses new literal roots").
#
# Each build's state lives under roots that one resolver names from the
# build's identity: BuildIdentity (Swift CmuxNextCompat, Rust
# cmux_agent_pane_policy::build_identity), ChiefHome / cli/chief/home.rs and
# AcpmuxEnvironment / environment.rs. A new literal state root in product code
# (`~/.cmux/chief`, `~/.cmux/mux`, `~/.acpmux`, `Application Support/cmux`,
# `cmux/tags/`, `cmux/builds/`, `cmux-next/tags/`, `cmux-next/builds/`)
# bypasses them and lets one build read or write another build's state.
# Ask the resolver for the path instead.
#
# Scope: Swift under Packages/macOS/CmuxNext and Packages/macOS/CmuxUpdater
# (the packages whose changes run cmux-next.yml), Rust under cmux-tui/crates,
# without test folders and *tests.rs / *Tests.swift files; lines that start
# with a comment do not count (inline #[cfg(test)] modules do).
# Existing sites are rows of scripts/cmux-next/state-roots-baseline.tsv:
# path<TAB>matching lines<TAB>keep|move<TAB>reason (`keep` = a resolver or a
# reviewed use, `move` = should ask a resolver). A file with more matches
# than its row, or matches and no row, fails. A file with fewer matches (or
# none left) prints a note to lower or delete its row; --strict-rows makes it
# fail, which CI's step passes (scripts/ci/cmux-next-slow-checks.txt,
# check-pool-whole.txt), so a PR still lowers the row before it merges and the
# ratchet only goes down. The pre-push gate runs it without the flag, like the
# sibling ratchets (check-no-raw-spawn.py, check-no-process-scan.py): a push
# that removed a site is never refused for it (fs-agent-lane-39, 2026-11-27:
# lane/shrink-census-r3's WIP checkpoint refused 18 h for two stale
# classic-ids rows, "no longer has com.cmuxterm.app: delete its row").
#
# Second check, per line, on the NEXT-vs-Classic axis (goal
# next-zero-classic-footprint-all-surfaces): cmux NEXT never names cmux
# Classic's paths or ids. Per matched text (not per line number) it flags
# `.config/cmux`, `.local/state/cmux`, `Library/Caches/cmux`, `.cache/cmux`,
# `Library/Logs/cmux` (each not followed by `-next` or another name char),
# `/tmp/cmux*.sock` (not `/tmp/cmux-next*`), the bare `com.cmuxterm.app` id
# (not followed by `.`; so `com.cmuxterm.app.next` passes, and a UserDefaults
# suite or CFPreferences domain naming Classic is caught by its literal), and
# an assembled `appendingPathComponent("cmux")` / `.join("cmux")`. Scope:
# Swift under Packages/macOS, Rust under cmux-tui/crates, webviews/ and
# scripts/cmux-next, without tests and fixtures; comment lines do not count.
# Allowed texts are rows of scripts/cmux-next/classic-ids-baseline.tsv (frozen) and of
# classic-ids-baseline.d/<path, / as %2F>.tsv (a new row's file):
# path<TAB>matched text<TAB>count<TAB>keep|move<TAB>reason. `keep` = a reviewed
# Classic read by design (session transfer, MDM forced prefs, the Classic
# importer, harnesses that drive Classic); `move` = reason starts `lane A`
# (state roots, lane/next-own-state-roots) or `lane B` (reads behind consent,
# lane/classic-reads-behind-consent), whose PR deletes the row. More
# occurrences than a row or an unlisted text fail; a row with fewer is a note
# (a failure with --strict-rows), as above.
#
# Usage: scripts/cmux-next/check-state-roots.sh [repo-root] [--list] [--strict-rows]
#   --list         print every matching line and exit 0.
#   --strict-rows  a row above the tree's count (lower or delete it) fails too.
set -euo pipefail

root=""
list=0
strict_rows=0
for arg in "$@"; do
  case "$arg" in
    --list) list=1 ;;
    --strict-rows) strict_rows=1 ;;
    -h|--help) sed -n '2,45p' "$0"; exit 0 ;;
    *) root="$arg" ;;
  esac
done
root="${root:-$(git rev-parse --show-toplevel)}"
baseline="$root/scripts/cmux-next/state-roots-baseline.tsv"
pattern='\.cmux/(chief|mux)|["/]\.acpmux(["/]|$)|"\.cmux"|Application Support/cmux([^A-Za-z0-9_-]|$)|cmux(-next)?/(tags|builds)(["/]|$)'

# Single-pass parallel file walker + matcher for both state-roots and classic-ids.
# Walks the union of scopes once (in parallel across top-level scopes) and reads + matches each
# candidate file once across forked workers, eliminating duplicate walks, duplicate reads, and
# single-threaded per-file grep/awk spawns.
_scan_tmp_sr=""
_scan_tmp_ids=""
_scan_cleanup() {
  local rc=$?
  [[ -n "$_scan_tmp_sr" ]] && rm -f "$_scan_tmp_sr"
  [[ -n "$_scan_tmp_ids" ]] && rm -f "$_scan_tmp_ids"
  return "$rc"
}
trap _scan_cleanup EXIT

run_unified_scan() {
  _scan_tmp_sr="$(mktemp "${TMPDIR:-/tmp}/check-state-roots-sr.XXXXXX")"
  _scan_tmp_ids="$(mktemp "${TMPDIR:-/tmp}/check-state-roots-ids.XXXXXX")"
  python3 -I - "$root" "$_scan_tmp_sr" "$_scan_tmp_ids" <<'PY'
import multiprocessing
import os
import re
import sys

root, sr_out_path, ids_out_path = sys.argv[1], sys.argv[2], sys.argv[3]

SR_PRUNE = frozenset(("target", ".build", "tests", "Tests", "node_modules", "fixtures", "benches"))
IDS_PRUNE = frozenset(("target", ".build", "tests", "Tests", "__tests__", "node_modules", "fixtures", "benches", "dist"))

SR_NEEDLES = (
    b".cmux/", b".acpmux", b'".cmux"', b"Application Support/cmux",
    b"cmux/tags", b"cmux/builds", b"cmux-next/tags", b"cmux-next/builds",
)
IDS_NEEDLES = (
    b".config/cmux", b".local/state/cmux", b"Library/Caches/cmux", b".cache/cmux",
    b"Library/Logs/cmux", b"/tmp/cmux", b"com.cmuxterm.app", b'"cmux"',
)

SR_RE = re.compile(
    r'\.cmux/(?:chief|mux)|["/]\.acpmux(?:["/]|$)|"\.cmux"'
    r'|Application Support/cmux(?:[^A-Za-z0-9_-]|$)|cmux(?:-next)?/(?:tags|builds)(?:["/]|$)'
)
COMMENT_RE = re.compile(r'^[ \t]*(?://|/\*|\*(?:[ \t]|$))')
HASH_COMMENT_RE = re.compile(r'^[ \t]*#')
IDS_RE = re.compile(
    r'(?:\.config|\.local/state|Library/Caches|\.cache|Library/Logs)/cmux(?:[^A-Za-z0-9_-]|$)'
    r'|/tmp/cmux[^"\' ]*\.sock'
    r'|com\.cmuxterm\.app(?:[^.A-Za-z0-9_-]|$)'
    r'|(?:appendingPathComponent|appending|push)\((?:path: |component: )?"cmux"[,)]'
    r'|join\([^()]*"cmux"[,)]'
)
IDS_DOT_SUB = re.compile(r'cmux.$')
IDS_TRAIL_SUB = re.compile(r'[,)]$')

TOP_SCOPES = (
    ("Packages/macOS", (".swift",), (".swift",), frozenset(("CmuxNext", "CmuxUpdater"))),
    ("cmux-tui/crates", (".rs",), (".rs",), None),
    ("webviews", (".ts", ".tsx", ".js", ".mjs"), (), frozenset()),
    ("scripts/cmux-next", (".sh", ".py", ".ts", ".js", ".mjs", ".swift"), (), frozenset()),
)

def walk_scope(args) -> list[tuple[str, int]]:
    top_rel, ids_exts, sr_exts, sr_subdirs = args
    top_abs = os.path.join(root, top_rel)
    if not os.path.isdir(top_abs):
        return []
    out: list[tuple[str, int]] = []
    stack: list[tuple[str, str, bool, bool, int]] = [(top_abs, top_rel, sr_subdirs is None, True, 0)]
    while stack:
        abs_dir, rel_dir, in_sr, in_ids, depth = stack.pop()
        try:
            it = os.scandir(abs_dir)
        except OSError:
            continue
        with it:
            for entry in it:
                name = entry.name
                try:
                    is_dir = entry.is_dir(follow_symlinks=False)
                except OSError:
                    continue
                if is_dir:
                    child_sr = in_sr
                    if depth == 0 and sr_subdirs is not None:
                        child_sr = name in sr_subdirs
                    if child_sr and name in SR_PRUNE:
                        child_sr = False
                    child_ids = in_ids and (name not in IDS_PRUNE)
                    if child_sr or child_ids:
                        stack.append((entry.path, f"{rel_dir}/{name}", child_sr, child_ids, depth + 1))
                    continue
                try:
                    if not entry.is_file(follow_symlinks=False):
                        continue
                except OSError:
                    continue
                flags = 0
                if in_sr and name.endswith(sr_exts):
                    if not (name.endswith("tests.rs") or name.endswith("Tests.swift")):
                        flags |= 1
                if in_ids and name.endswith(ids_exts):
                    if not (
                        name.endswith("tests.rs")
                        or name.endswith("Tests.swift")
                        or ".test." in name
                        or ".spec." in name
                        or "_test." in name
                        or name.startswith("test_")
                        or name == "check-state-roots.sh"
                    ):
                        flags |= 2
                if flags:
                    out.append((f"{rel_dir}/{name}", flags))
    return out

def scan_chunk(chunk: list[tuple[str, int]]) -> tuple[list[tuple[str, list[tuple[int, str]]]], dict[tuple[str, str], int]]:
    sr_hits: list[tuple[str, list[tuple[int, str]]]] = []
    ids_counts: dict[tuple[str, str], int] = {}
    join = os.path.join
    for rel, flags in chunk:
        try:
            with open(join(root, rel), "rb") as f:
                raw = f.read()
        except OSError:
            continue
        want_sr = bool(flags & 1) and any(n in raw for n in SR_NEEDLES)
        want_ids = bool(flags & 2) and any(n in raw for n in IDS_NEEDLES)
        if not want_sr and not want_ids:
            continue
        text = raw.decode("utf-8", errors="surrogateescape")
        lines = text.split("\n")
        if lines and lines[-1] == "":
            lines.pop()
        if want_sr:
            matched_lines: list[tuple[int, str]] = []
            for lno, line in enumerate(lines, 1):
                if SR_RE.search(line) and not COMMENT_RE.match(line):
                    matched_lines.append((lno, line))
            if matched_lines:
                sr_hits.append((rel, matched_lines))
        if want_ids:
            is_hash = rel.endswith((".sh", ".py"))
            for line in lines:
                if COMMENT_RE.match(line):
                    continue
                if is_hash and HASH_COMMENT_RE.match(line):
                    continue
                pos = 0
                while True:
                    m = IDS_RE.search(line, pos)
                    if m is None:
                        break
                    pos = m.end()
                    val = m.group(0)
                    if val.startswith("/tmp/cmux-next"):
                        continue
                    if val.startswith("com.cmuxterm.app"):
                        val = "com.cmuxterm.app"
                    elif val.startswith((".config", ".local", "Library", ".cache")):
                        val = IDS_DOT_SUB.sub("cmux", val)
                    elif not val.startswith("/tmp/"):
                        val = IDS_TRAIL_SUB.sub(")", val)
                    key = (rel, val)
                    ids_counts[key] = ids_counts.get(key, 0) + 1
    return sr_hits, ids_counts

existing_scopes = [s for s in TOP_SCOPES if os.path.isdir(os.path.join(root, s[0]))]
candidates: list[tuple[str, int]] = []
sr_all: list[tuple[str, list[tuple[int, str]]]] = []
ids_all: dict[tuple[str, str], int] = {}
workers = min(os.cpu_count() or 1, 8)
if workers > 1 and existing_scopes:
    try:
        ctx = multiprocessing.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            if len(existing_scopes) > 1:
                for part in pool.map(walk_scope, existing_scopes):
                    candidates.extend(part)
            else:
                candidates.extend(walk_scope(existing_scopes[0]))
            n = len(candidates)
            if n >= 256:
                chunk_size = max(64, (n + workers * 4 - 1) // (workers * 4))
                chunks = [candidates[i:i + chunk_size] for i in range(0, n, chunk_size)]
                for s_part, i_part in pool.map(scan_chunk, chunks):
                    sr_all.extend(s_part)
                    for k, v in i_part.items():
                        ids_all[k] = ids_all.get(k, 0) + v
            else:
                sr_all, ids_all = scan_chunk(candidates)
    except Exception:
        candidates = []
        for s in existing_scopes:
            candidates.extend(walk_scope(s))
        sr_all, ids_all = scan_chunk(candidates)
else:
    for s in existing_scopes:
        candidates.extend(walk_scope(s))
    sr_all, ids_all = scan_chunk(candidates)

sr_all.sort(key=lambda item: item[0].encode("utf-8", errors="surrogateescape"))
with open(sr_out_path, "w", encoding="utf-8", errors="surrogateescape") as f_sr:
    for rel, mlines in sr_all:
        for lno, line in mlines:
            f_sr.write(f"{rel}\t{lno}\t{line}\n")

with open(ids_out_path, "w", encoding="utf-8", errors="surrogateescape") as f_ids:
    for (rel, val), cnt in sorted(ids_all.items(), key=lambda kv: (kv[0][0].encode("utf-8", errors="surrogateescape"), kv[0][1].encode("utf-8", errors="surrogateescape"))):
        f_ids.write(f"{rel}\t{val}\t{cnt}\n")
PY
}

# Validate state-roots-baseline.tsv in one awk pass (replacing per-row awk spawns in a bash loop).
baseline_arg=""
if [[ -f "$baseline" ]]; then
  baseline_arg="$baseline"
  awk -F'\t' '
    /^[ \t]*$/ || /^#/ { next }
    NF < 4 || $2 !~ /^[0-9]+$/ || ($3 != "keep" && $3 != "move") || $4 == "" {
      print "check-state-roots: bad baseline row: " $1 "\t" $2 "\t" $3 "\t" $4
      exit 2
    }
    seen[$1]++ {
      print "check-state-roots: duplicate baseline row: " $1
      exit 2
    }
  ' "$baseline" >&2
fi

status=0
# Rows above the tree's count: the push removed debt and the row still names it.
stale_rows=""
run_unified_scan
sr_awk='
BEGIN {
  FS = "\t"
  nb = 0
  if (baseline != "") {
    while ((getline bline < baseline) > 0) {
      if (bline == "" || bline ~ /^#/) continue
      n = split(bline, bf, "\t")
      if (n >= 2) {
        lim[bf[1]] = bf[2] + 0
        b_order[++nb] = bf[1]
      }
    }
    close(baseline)
  }
}
{
  file = $1
  lno = $2
  # Preserve tabs in line content ($3..NF)
  line = substr($0, length(file) + length(lno) + 3)
  if (list_mode) {
    print file ":" lno ":" line
    next
  }
  if (file != cur_file) {
    if (cur_file != "") flush_file()
    cur_file = file
    nmatch = 0
  }
  nmatch++
  mlines[nmatch] = lno ":" line
}
function flush_file(    limit, i) {
  seen[cur_file] = 1
  limit = (cur_file in lim) ? lim[cur_file] : 0
  if (nmatch > limit) {
    print "E\tcheck-state-roots: " cur_file " has " nmatch " literal state root line(s), baseline " limit ":"
    for (i = 1; i <= nmatch; i++) {
      print "E\t  " cur_file ":" mlines[i]
    }
  } else if (nmatch < limit) {
    print "S\t  " cur_file " has " nmatch " line(s), baseline " limit ": lower its row in scripts/cmux-next/state-roots-baseline.tsv"
  }
}
END {
  if (!list_mode) {
    if (cur_file != "") flush_file()
    for (i = 1; i <= nb; i++) {
      p = b_order[i]
      if (lim[p] > 0 && !(p in seen)) {
        print "S\t  " p " has no literal state root left: delete its row in scripts/cmux-next/state-roots-baseline.tsv"
      }
    }
  }
}
'
if (( list )); then
  awk -v baseline="$baseline_arg" -v list_mode=1 "$sr_awk" "$_scan_tmp_sr"
else
  sr_report="$(awk -v baseline="$baseline_arg" -v list_mode=0 "$sr_awk" "$_scan_tmp_sr")"
  if [[ -n "$sr_report" ]]; then
    sr_errors="$(printf '%s\n' "$sr_report" | awk -F'\t' '$1 == "E" { print substr($0, 3) }')"
    if [[ -n "$sr_errors" ]]; then
      printf '%s\n' "$sr_errors" >&2
      status=1
    fi
    sr_stale="$(printf '%s\n' "$sr_report" | awk -F'\t' '$1 == "S" { print substr($0, 3) }')"
    [[ -n "$sr_stale" ]] && stale_rows+="$sr_stale"$'\n'
  fi
fi
# ---- Classic ids and paths, per matched text --------------------------------
ids_baseline="$root/scripts/cmux-next/classic-ids-baseline.tsv"
# The rows are the frozen TSV's plus classic-ids-baseline.d/, one file per path (RFD 0212: two pushes that add rows
# for different files touch different files). An entry file is named by its path with "%" as %25 and "/" as %2F,
# and holds only that path's rows, in the TSV's columns.
ids_entries="$root/scripts/cmux-next/classic-ids-baseline.d"
ids_baselines=()
[[ -f "$ids_baseline" ]] && ids_baselines+=("$ids_baseline")
if [[ -d "$ids_entries" ]]; then
  while IFS= read -r -d '' f; do ids_baselines+=("$f"); done \
    < <(find "$ids_entries" -maxdepth 1 -type f -name '*.tsv' -print0 | LC_ALL=C sort -z)
fi
ids_found() {
  cat "$_scan_tmp_ids"
}

if (( list )); then
  ids_found | awk -F'\t' '{ print $1 ": " $2 " (x" $3 ")" }'
  exit 0
fi
if (( ${#ids_baselines[@]} )); then
  # Validate rows before comparing; an entry file's rows all name its own path.
  bad="$(awk -F'\t' -v entries="$ids_entries/" '/^#/ || NF == 0 { next }
    NF < 5 || $3 !~ /^[0-9]+$/ || ($4 != "keep" && $4 != "move") || ($4 == "move" && $5 !~ /^lane [AB]/) { print; next }
    index(FILENAME, entries) == 1 { name = substr(FILENAME, length(entries) + 1); sub(/\.tsv$/, "", name)
      gsub(/%2F/, "/", name); gsub(/%25/, "%", name)
      if ($1 != name) { print "in the entry file of " name ", a row of another path\t" $1 "\t" $2; next } }
    seen[$1 FS $2]++ { print "duplicate\t" $1 "\t" $2 }' "${ids_baselines[@]}")"
  if [[ -n "$bad" ]]; then
    echo "check-state-roots: bad classic-ids baseline row(s) (path, text, count, keep|move, reason; move names lane A or B):" >&2
    printf '%s\n' "$bad" >&2
    exit 2
  fi
fi
ids_report="$( { (( ${#ids_baselines[@]} )) && cat "${ids_baselines[@]}" | sed 's/^/B\t/' | grep -vE '^B	(#|$)' || true; ids_found | sed 's/^/F\t/'; } \
  | awk -F'\t' '
    # A row written before keys were bare (a trailing quote, slash or comma) reads as its bare key,
    # so a row the base adds the old way still matches, under this check and the one before it.
    # A row for an id that only starts with the Classic id (com.cmuxterm.appx) names nothing this check finds;
    # the installed copy the pre-push hook runs still counts it, so it stays until that copy has this rule.
    $1 == "B" { t = $3
      if (t ~ /^com\.cmuxterm\.app[A-Za-z0-9_-]/) next
      if (t ~ /^com\.cmuxterm\.app([^.]|$)/) t = "com.cmuxterm.app"
      else if (t ~ /^(\.config|\.local|Library|\.cache)/) sub(/cmux.$/, "cmux", t)
      else if (t !~ /^\/tmp\//) sub(/[,)]$/, ")", t)
      lim[$2 FS t] += $4; next }
    $1 == "F" { key = $2 FS $3; seen[key] = 1
      l = (key in lim) ? lim[key] : 0
      if ($4 > l) printf "  %s has %d x %s, baseline %d (names a Classic path or id)\n", $2, $4, $3, l
      else if ($4 < l) printf "  %s has %d x %s, baseline %d: lower its row in scripts/cmux-next/classic-ids-baseline.tsv or .d/\n", $2, $4, $3, l }
    END { for (k in lim) if (!(k in seen) && lim[k] > 0) { split(k, p, FS); printf "  %s no longer has %s: delete its row in scripts/cmux-next/classic-ids-baseline.tsv or .d/\n", p[1], p[2] } }' )"
ids_stale="$(printf '%s\n' "$ids_report" | grep -E ': (lower|delete) its row in ' || true)"
[[ -n "$ids_stale" ]] && stale_rows+="$ids_stale"$'\n'
ids_report="$(printf '%s\n' "$ids_report" | grep -vE ': (lower|delete) its row in ' || true)"
if [[ -n "$ids_report" ]]; then
  echo "check-state-roots: cmux NEXT must not name cmux Classic's paths or ids (.config/cmux, .local/state/cmux, Library/Caches/cmux, .cache/cmux, Library/Logs/cmux, /tmp/cmux*.sock, com.cmuxterm.app, an assembled \"cmux\" folder):" >&2
  printf '%s\n' "$ids_report" | LC_ALL=C sort >&2
  echo "check-state-roots: use com.cmuxterm.app.next and the cmux-next roots from the build's resolver; a reviewed Classic read is a row in its own file, scripts/cmux-next/classic-ids-baseline.d/<path, / as %2F>.tsv." >&2
  status=1
fi

if [[ -n "$stale_rows" ]]; then
  if (( strict_rows )); then
    echo "check-state-roots: these baseline rows name more sites than the tree has; lower or delete them:" >&2
    status=1
  else
    echo "check-state-roots: note: these baseline rows name more sites than the tree has; lower or delete them (CI's step fails on them, --strict-rows):" >&2
  fi
  printf '%s' "$stale_rows" | LC_ALL=C sort >&2
fi
if (( status )); then
  echo "check-state-roots: ask the build's resolver for state paths (BuildIdentity, ChiefHome, AcpmuxEnvironment; Rust build_identity, cli/chief/home.rs, environment.rs), never a literal root." >&2
else
  echo "check-state-roots: ok"
fi
exit "$status"
