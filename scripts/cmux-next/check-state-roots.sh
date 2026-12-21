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

# Product source files, repo-relative, sorted.
files() {
  local scope ext
  for pair in "cmux-tui/crates:rs" "Packages/macOS/CmuxNext:swift" "Packages/macOS/CmuxUpdater:swift"; do
    scope="${pair%%:*}"; ext="${pair##*:}"
    [[ -d "$root/$scope" ]] || continue
    (cd "$root" && find "$scope" \
      \( -type d \( -name target -o -name .build -o -name tests -o -name Tests -o -name node_modules \
         -o -name fixtures -o -name benches \) -prune \) \
      -o \( -type f -name "*.$ext" ! -name '*tests.rs' ! -name '*Tests.swift' -print \))
  done | LC_ALL=C sort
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
sr_awk='
BEGIN {
  FS = "\t"
  re = "\\.cmux/(chief|mux)|[\"/]\\.acpmux([\"/]|$)|\"\\.cmux\"|Application Support/cmux([^A-Za-z0-9_-]|$)|cmux(-next)?/(tags|builds)([\"/]|$)"
  cm = "^[ \t]*(//|/\\*|\\*([ \t]|$))"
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
  file = $0
  if (file == "") next
  full = root "/" file
  nmatch = 0
  lno = 0
  while ((getline line < full) > 0) {
    lno++
    if (line ~ re && line !~ cm) {
      if (list_mode) {
        print file ":" lno ":" line
      } else {
        nmatch++
        mlines[nmatch] = lno ":" line
      }
    }
  }
  close(full)
  if (list_mode || nmatch == 0) next
  seen[file] = 1
  limit = (file in lim) ? lim[file] : 0
  if (nmatch > limit) {
    print "E\tcheck-state-roots: " file " has " nmatch " literal state root line(s), baseline " limit ":"
    for (i = 1; i <= nmatch; i++) {
      print "E\t  " file ":" mlines[i]
    }
  } else if (nmatch < limit) {
    print "S\t  " file " has " nmatch " line(s), baseline " limit ": lower its row in scripts/cmux-next/state-roots-baseline.tsv"
  }
}
END {
  if (!list_mode) {
    for (i = 1; i <= nb; i++) {
      p = b_order[i]
      if (lim[p] > 0 && !(p in seen)) {
        print "S\t  " p " has no literal state root left: delete its row in scripts/cmux-next/state-roots-baseline.tsv"
      }
    }
  }
}
'
sr_candidates() {
  local sr_hits
  sr_hits="$(files | (cd "$root" && python3 -c '
import sys
needles = (b".cmux/", b".acpmux", b"\".cmux\"", b"Application Support/cmux", b"cmux/tags", b"cmux/builds", b"cmux-next/tags", b"cmux-next/builds")
for rel in sys.stdin:
    rel = rel.rstrip("\r\n")
    if not rel:
        continue
    try:
        with open(rel, "rb") as f:
            raw = f.read()
    except OSError:
        continue
    if any(n in raw for n in needles):
        sys.stdout.write(rel + "\n")
') || true)"
  [[ -n "$sr_hits" ]] || return 0
  printf '%s\n' "$sr_hits" | tr '\n' '\0' | (cd "$root" && xargs -0 grep -lE "$pattern" 2>/dev/null) | LC_ALL=C sort || true
}
if (( list )); then
  sr_candidates | awk -v root="$root" -v baseline="$baseline_arg" -v list_mode=1 "$sr_awk"
else
  sr_report="$( sr_candidates | awk -v root="$root" -v baseline="$baseline_arg" -v list_mode=0 "$sr_awk" )"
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
ids_awk='
BEGIN {
  FS = "\t"
  suf = "([^A-Za-z0-9_-]|$)"
  re = "(\\.config|\\.local/state|Library/Caches|\\.cache|Library/Logs)/cmux" suf \
    "|/tmp/cmux[^\"\047 ]*\\.sock" \
    "|com\\.cmuxterm\\.app([^.A-Za-z0-9_-]|$)" \
    "|(appendingPathComponent|appending|push)\\((path: |component: )?\"cmux\"[,)]" \
    "|join\\([^()]*\"cmux\"[,)]"
}
FNR == 1 { hash = (FILENAME ~ /\.(sh|py)$/) }
{
  line = $0
  if (line ~ /^[ \t]*(\/\/|\/\*|\*([ \t]|$))/) next
  if (hash && line ~ /^[ \t]*#/) next
  while (match(line, re)) {
    m = substr(line, RSTART, RLENGTH)
    line = substr(line, RSTART + RLENGTH)
    if (m ~ /^\/tmp\/cmux-next/) continue
    # The key is the bare text: the character after it (a quote, slash, space,
    # comma or paren) is context, so rewording a line keeps its baseline row.
    if (m ~ /^com\.cmuxterm\.app/) m = "com.cmuxterm.app"
    else if (m ~ /^(\.config|\.local|Library|\.cache)/) sub(/cmux.$/, "cmux", m)
    else if (m !~ /^\/tmp\//) sub(/[,)]$/, ")", m)
    print FILENAME "\t" m
  }
}'

ids_files() {
  local scope ext
  for pair in "Packages/macOS:swift" "cmux-tui/crates:rs" "webviews:ts tsx js mjs" "scripts/cmux-next:sh py ts js mjs swift"; do
    scope="${pair%%:*}"; ext="${pair##*:}"
    [[ -d "$root/$scope" ]] || continue
    local names=()
    for e in $ext; do names+=(-o -name "*.$e"); done
    (cd "$root" && find "$scope" \
      \( -type d \( -name target -o -name .build -o -name tests -o -name Tests -o -name __tests__ -o -name node_modules \
         -o -name fixtures -o -name benches -o -name dist \) -prune \) \
      -o \( -type f \( -name '*.NONE' "${names[@]}" \) ! -name '*tests.rs' ! -name '*Tests.swift' ! -name '*.test.*' \
         ! -name '*.spec.*' ! -name '*_test.*' ! -name 'test_*' ! -name 'check-state-roots.sh' -print \))
  done | LC_ALL=C sort
}

ids_found() {
  # Pre-filter on exact literal byte needles covering every branch of ids_awk so awk only opens matching files.
  local cmux_hits
  cmux_hits="$(cd "$root" && ids_files | python3 -c '
import sys
needles = (b".config/cmux", b".local/state/cmux", b"Library/Caches/cmux", b".cache/cmux", b"Library/Logs/cmux", b"/tmp/cmux", b"com.cmuxterm.app", b"\"cmux\"")
for rel in sys.stdin:
    rel = rel.rstrip("\r\n")
    if not rel:
        continue
    try:
        with open(rel, "rb") as f:
            raw = f.read()
    except OSError:
        continue
    if any(n in raw for n in needles):
        sys.stdout.write(rel + "\n")
' || true)"
  [[ -n "$cmux_hits" ]] || return 0
  (cd "$root" && printf '%s\n' "$cmux_hits" | tr '\n' '\0' | xargs -0 awk "$ids_awk" 2>/dev/null) | LC_ALL=C sort | uniq -c \
    | awk '{ n = $1; sub(/^ *[0-9]+ /, ""); print $0 "\t" n }'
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
