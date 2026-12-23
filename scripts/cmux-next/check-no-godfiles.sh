#!/usr/bin/env bash
# Fails when cmux-next code grows into a god file or a god type.
#
# Swift (Packages/macOS/CmuxNext), absolute limits:
#   - 400 lines per file (tests 600), at most 3 top-level types per source file.
# Swift, ratcheted:
#   - 1000 lines per type: the sum of a type's top-level declaration and all of
#     its extensions in the same module (nested types count toward the outer
#     type). Extensions of types the module does not declare are not counted.
# Rust (cmux-tui/**/*.rs, tracked files), ratcheted:
#   - 1000 lines and 60 functions per file (test files: 1500 lines, 120 fns).
#
# Ratchet: scripts/cmux-next/godfile-baseline.tsv lists every type or file that
# was over budget when the rule landed. A listed entry may stay over budget but
# may never grow past its baseline numbers. Anything not listed must meet the
# budget. When a listed entry shrinks, lower its baseline with
#   scripts/cmux-next/check-no-godfiles.sh --update-baseline
# (it only lowers numbers and drops entries that now meet the budget; it never
# raises a number or adds an entry).
#
# --only swift checks the Swift files and types; --only rust checks the cmux-tui
# Rust files. CI runs them as separate steps so one half never hides the other.
# --update-baseline rewrites the whole baseline, so it takes no --only.
#
# --base REF scopes the check to one change: an entry over its budget fails only
# when it is bigger than in REF's tree (pushed past its budget, grown further
# while over, or new). One already over budget in REF that this change did not
# grow is a note, so a god file on the base never fails an unrelated pull
# request. A pull request passes its merge commit's first parent (HEAD^1). An
# unknown REF checks every file, as without --base.
#
# --file PATH (repeatable, repository-relative) measures only those files: a
# Rust or Swift file's own limits, and each Swift type of the named Swift
# files' modules (a type spans all its extensions in its module). safe-push
# passes the files a push changes; CI scans everything.
#
# GODFILES_WARN_SLACK=PCT (CI: 20) is the warning tier: an entry over its
# allowance (its baseline, else its budget) by at most PCT% of its budget is
# ratchet debt, printed as a `::warning title=ratchet debt::` annotation, and
# passes; over that hard ceiling (a new type: 1200 lines at 20) it fails. The
# top-level type count per Swift file has no slack. --update-baseline ignores it.
#
# Usage: scripts/cmux-next/check-no-godfiles.sh [--update-baseline | --only swift|rust] [--base REF] [--file PATH]... [package-root]
set -euo pipefail

update=0
only=all
base_ref=""
files=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --update-baseline) update=1; shift ;;
    --base)
      [[ -n "${2:-}" ]] || { echo "--base takes a commit" >&2; exit 2; }
      base_ref="$2"
      shift 2 ;;
    --file)
      [[ -n "${2:-}" ]] || { echo "--file takes a repository-relative path" >&2; exit 2; }
      files+="$2"$'\n'
      shift 2 ;;
    --only)
      case "${2:-}" in
        swift | rust) only="$2" ;;
        *) echo "--only takes swift or rust, got '${2:-}'" >&2; exit 2 ;;
      esac
      shift 2 ;;
    *) break ;;
  esac
done
if (( update )) && [[ "$only" != all || -n "$base_ref" || -n "$files" ]]; then
  echo "--update-baseline rewrites every entry; run it without --only, --base or --file" >&2
  exit 2
fi
check_swift=0; check_rust=0
[[ "$only" != rust ]] && check_swift=1
[[ "$only" != swift ]] && check_rust=1
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${1:-$(git -C "$script_dir" rev-parse --show-toplevel)/Packages/macOS/CmuxNext}"
while [[ "$root" == */ && "$root" != / ]]; do root="${root%/}"; done
repo="$(git -C "$root" rev-parse --show-toplevel)"
baseline="$script_dir/godfile-baseline.tsv"

swift_file_limit=400
swift_test_file_limit=600
swift_type_limit=1000
rust_file_limit=1000
rust_fn_limit=60
rust_test_file_limit=1500
rust_test_fn_limit=120
# A Rust function declaration line (free fn, method, trait item).
rust_fn_re='^[[:space:]]*(pub(\([a-z:_ ]+\))? +)?(default +)?(const +)?(async +)?(unsafe +)?(extern +"[A-Za-z]+" +)?fn +[A-Za-z_]'

status=0
slack="${GODFILES_WARN_SLACK:-0}"
[[ "$slack" =~ ^[0-9]+$ ]] || { echo "GODFILES_WARN_SLACK takes a whole percentage, got '$slack'" >&2; exit 2; }
(( update )) && slack=0

# Measure ROOT's package and REPO's cmux-tui. REV names the tree the files come
# from when they are an archive of a commit (ls-tree), not a checkout (ls-files).
# Rows: "kind<TAB>key<TAB>lines<TAB>fns<TAB>line-limit<TAB>fn-limit"; for a
# swift-file row, fns is its top-level type count and fn-limit the type limit
# (0: no type limit, in tests).
# --file scoping. in_files keeps the stdin paths that are named (all without --file).
pkg_rel() { # root repo -> the package path relative to the repository (symlinks resolved)
  local r p
  p="$(cd "$2" && pwd -P)"
  if [[ -d "$1" ]]; then
    r="$(cd "$1" && pwd -P)"
    [[ "$r" == "$p" ]] && return 0
    echo "${r#"$p"/}"
  else
    r="${1#"$2"/}"
    r="${r#"$p"/}"
    [[ "$r" == "$p" || "$r" == "$2" ]] && return 0
    echo "$r"
  fi
}
promisor_remote() { # the remote missing blobs come from, by any name; empty in a full clone
  local name
  name="$(git -C "$repo" config --get extensions.partialclone 2>/dev/null || true)"
  if [[ -z "$name" ]]; then
    name="$(git -C "$repo" config --get-regexp '^remote\..*\.promisor$' 2>/dev/null |
      awk '$2 == "true" { k = $1; sub(/^remote\./, "", k); sub(/\.promisor$/, "", k); print k; exit }' || true)"
  fi
  [[ -n "$name" && "$(git -C "$repo" config --get "remote.$name.promisor" 2>/dev/null)" == true ]] && printf '%s\n' "$name"
  return 0
}
fetch_blobs() { # stdin: blob ids a blobless clone lacks; fetch them from its promisor remote in one pack
  local remote ids
  ids="$(cat)"
  # Nothing missing, no fetch: `git fetch --stdin REMOTE` with an empty stdin falls back to the
  # remote's own refspecs and fetches every branch it names. That took 12-25 s in agent-preflight's
  # pr-head clone (+refs/heads/*) for a PR whose one base blob was already local, past the check's
  # 12 s bound (cmux#85044, run 49701921609, 2026-12-16).
  [[ -n "$ids" ]] || return 0
  remote="$(promisor_remote)"
  [[ -n "$remote" ]] || return 0
  printf '%s\n' "$ids" |
    GIT_NO_LAZY_FETCH=1 git -C "$repo" -c fetch.negotiationAlgorithm=noop fetch --no-recurse-submodules --quiet --no-tags \
      --no-write-fetch-head --no-auto-maintenance --recurse-submodules=no --filter=blob:none --stdin "$remote" \
      2>/dev/null || true
}
in_files() { if [[ -z "$files" ]]; then cat; else grep -xF -f <(printf '%s' "$files") || true; fi; }
swift_files() { # root repo -> NUL-separated Swift files to measure
  local root="$1" repo="$2" pkg pkg_prefix rel
  [[ -d "$root" ]] || return 0
  if [[ -z "$files" ]]; then
    find "$root/Sources" "$root/Tests" -name '*.swift' -print0 2>/dev/null
    return 0
  fi
  pkg="$(pkg_rel "$root" "$repo")"
  pkg_prefix="${pkg:+$pkg/}"
  while IFS= read -r rel; do
    [[ "$rel" == "${pkg_prefix}"Sources/*.swift || "$rel" == "${pkg_prefix}"Tests/*.swift ]] || continue
    [[ -f "$repo/$rel" ]] && printf '%s\0' "$repo/$rel"
  done < <(printf '%s' "$files")
  return 0
}
type_dirs() { # root repo -> module directories whose types to measure
  local root="$1" repo="$2" pkg pkg_prefix rel module
  [[ -d "$root/Sources" ]] || return 0
  if [[ -z "$files" ]]; then echo "$root/Sources"; return 0; fi
  pkg="$(pkg_rel "$root" "$repo")"
  pkg_prefix="${pkg:+$pkg/}"
  while IFS= read -r rel; do
    [[ "$rel" == "${pkg_prefix}"Sources/*.swift ]] || continue
    module="${rel#"${pkg_prefix}"Sources/}"; module="${module%%/*}"
    [[ -d "$root/Sources/$module" ]] && echo "$root/Sources/$module"
  done < <(printf '%s' "$files") | sort -u
  return 0
}
# Top-level primary Swift declarations (extensions and small nested helpers are fine).
swift_type_re='^(public |internal |package |fileprivate |private |final |nonisolated |indirect |@MainActor |@Observable |@frozen )*(final )?(class|struct|enum|actor|protocol) '
# count_rows KIND PREFIX: one row per NUL-separated path on stdin (PREFIX + path is
# the file; a Swift path is relative to ROOT/, a Rust path to REPO/). Lines are
# newline characters (wc -l); the count is matching lines (grep -cE). Uses a fork
# pool across CPU cores on large file sets.
count_rows() {
  KIND="$1" PREFIX="$2" \
  SFL=$swift_file_limit STFL=$swift_test_file_limit RFL=$rust_file_limit RFN=$rust_fn_limit \
  RTFL=$rust_test_file_limit RTFN=$rust_test_fn_limit python3 -I -c '
import multiprocessing, os, re, sys, threading

kind = os.environ["KIND"]
prefix = os.environ["PREFIX"]
sfl = int(os.environ["SFL"]); stfl = int(os.environ["STFL"])
rfl = int(os.environ["RFL"]); rfn = int(os.environ["RFN"])
rtfl = int(os.environ["RTFL"]); rtfn = int(os.environ["RTFN"])
SWIFT_RE = re.compile(rb"^(?:public |internal |package |fileprivate |private |final |nonisolated |indirect |@MainActor |@Observable |@frozen )*(?:final )?(?:class|struct|enum|actor|protocol) ", re.M)
RUST_RE = re.compile(rb"^[ \t\r\f\v]*(?:pub(?:\([a-z:_ ]+\))? +)?(?:default +)?(?:const +)?(?:async +)?(?:unsafe +)?(?:extern +\"[A-Za-z]+\" +)?fn +[A-Za-z_]", re.M)
RUST_TEST_DIR = re.compile(r"/(?:tests|benches|examples)/")
RUST_TEST_FILE = re.compile(r"(?:^|/|_)tests\.rs$")
SWIFT_TEST_DIR = re.compile(r"(?:^|/)Tests/")

raw_in = sys.stdin.buffer.read()
paths = [p.decode("utf-8", "surrogateescape") for p in raw_in.split(b"\0") if p]

def work(batch):
    out = []
    is_swift = (kind == "swift-file")
    for path in batch:
        if is_swift:
            f = path
            rel = path[len(prefix):] if path.startswith(prefix) else path
        else:
            rel = path
            f = prefix + path
            if not os.path.isfile(f):
                continue
        try:
            with open(f, "rb") as fh:
                data = fh.read()
        except OSError:
            continue
        lines = data.count(b"\n")
        if is_swift:
            cnt = len(SWIFT_RE.findall(data))
            lim, clim = (stfl, 0) if SWIFT_TEST_DIR.search(rel) else (sfl, 3)
        else:
            cnt = len(RUST_RE.findall(data)) if b"fn " in data else 0
            if RUST_TEST_DIR.search(rel) or RUST_TEST_FILE.search(rel):
                lim, clim = rtfl, rtfn
            else:
                lim, clim = rfl, rfn
        out.append(f"{kind}\t{rel}\t{lines}\t{cnt}\t{lim}\t{clim}\n")
    return out

def usable_cpus():
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1

workers = min(usable_cpus(), 8)
if len(paths) >= 128 and workers >= 2 and sys.platform != "win32" and threading.active_count() == 1:
    chunk = max(32, (len(paths) + workers * 4 - 1) // (workers * 4))
    batches = [paths[i:i + chunk] for i in range(0, len(paths), chunk)]
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        rows = work(paths)
    else:
        try:
            parts = pool.map(work, batches)
            pool.close()
            pool.join()
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        rows = [r for part in parts for r in part]
else:
    rows = work(paths)
sys.stdout.write("".join(rows))
'
}
# Single-pass Swift measurement: reads each Swift file once for both swift-file
# absolute limits and swift-type per-module declaration + extension line sums.
# When SCANDIR_ROOT is set, discovers *.swift under Sources/ and Tests/ via os.scandir.
measure_swift_files() { # root repo [scandir_flag]
  local root="$1" repo="$2" scandir_mode="${3:-0}" want_rel="" pkg pkg_prefix root_canon repo_canon
  while [[ "$root" == */ && "$root" != / ]]; do root="${root%/}"; done
  root_canon="$(cd "$root" 2>/dev/null && pwd -P || printf '%s' "${root%/}")"
  repo_canon="$(cd "$repo" 2>/dev/null && pwd -P || printf '%s' "${repo%/}")"
  pkg="$(pkg_rel "$root" "$repo")"
  pkg_prefix="${pkg:+$pkg/}"
  if [[ -n "$files" ]]; then
    if [[ -z "$pkg" ]]; then
      want_rel="$files"
    else
      want_rel="$(printf '%s' "$files" | awk -v p="$pkg_prefix" 'index($0, p) == 1 { print substr($0, length(p) + 1) }')"
    fi
  fi
  SCANDIR_ROOT="$root" SCANDIR_MODE="$scandir_mode" \
  PREFIX="${root%/}/" PREFIX_CANON="${root_canon%/}/" \
  PREFIX_REPO="${repo%/}/${pkg_prefix}" PREFIX_REPO_CANON="${repo_canon%/}/${pkg_prefix}" \
  SFL=$swift_file_limit STFL=$swift_test_file_limit \
  STL=$swift_type_limit FILE_SCOPED="${files:+1}" WANT_FILES="$want_rel" python3 -I -c '
import multiprocessing, os, re, sys, threading

prefixes = [p for p in (os.environ.get("PREFIX", ""), os.environ.get("PREFIX_CANON", ""), os.environ.get("PREFIX_REPO", ""), os.environ.get("PREFIX_REPO_CANON", "")) if p]
sfl = int(os.environ["SFL"]); stfl = int(os.environ["STFL"]); stl = int(os.environ["STL"])
scoped = bool(os.environ.get("FILE_SCOPED"))
want = {w for w in os.environ.get("WANT_FILES", "").split("\n") if w} if scoped else set()
scandir_mode = os.environ.get("SCANDIR_MODE") == "1"
scandir_root = os.environ.get("SCANDIR_ROOT", "")

SWIFT_RE = re.compile(rb"^(?:public |internal |package |fileprivate |private |final |nonisolated |indirect |@MainActor |@Observable |@frozen )*(?:final )?(?:class|struct|enum|actor|protocol) ", re.M)
SWIFT_TEST_DIR = re.compile(r"(?:^|/)Tests/")
MOD_PREFIX_RE = re.compile(rb"^(?:@[A-Za-z_]+(?:\([^)]*\))?|public|internal|package|fileprivate|private|final|nonisolated|indirect|open) +")
DECL_HEAD_RE = re.compile(rb"^(class|struct|enum|actor|protocol|extension) +([A-Za-z_][A-Za-z0-9_]*)")

def discover_swift(root_dir):
    found = []
    for sub in ("Sources", "Tests"):
        top = os.path.join(root_dir, sub)
        if not os.path.isdir(top):
            continue
        stack = [top]
        while stack:
            d = stack.pop()
            try:
                with os.scandir(d) as it:
                    for e in it:
                        try:
                            if e.is_dir(follow_symlinks=False):
                                stack.append(e.path)
                            elif e.name.endswith(".swift"):
                                found.append(e.path)
                        except OSError:
                            continue
            except OSError:
                continue
    return found

if scandir_mode:
    raw_files = discover_swift(scandir_root)
else:
    raw_files = [p.decode("utf-8", "surrogateescape") for p in sys.stdin.buffer.read().split(b"\0") if p]

dedup = []
seen = set()
for f in raw_files:
    rel = f
    for pref in prefixes:
        if rel.startswith(pref):
            rel = rel[len(pref):].lstrip("/")
            break
    if rel in seen:
        continue
    seen.add(rel)
    dedup.append((f, rel))

def work(batch):
    rows = []
    declared = set()
    total = {}
    for f, rel in batch:
        try:
            with open(f, "rb") as fh:
                data = fh.read()
        except OSError:
            continue
        if not scoped or rel in want:
            nlines = data.count(b"\n")
            cnt = len(SWIFT_RE.findall(data))
            lim, clim = (stfl, 0) if SWIFT_TEST_DIR.search(rel) else (sfl, 3)
            rows.append(f"swift-file\t{rel}\t{nlines}\t{cnt}\t{lim}\t{clim}\n")
        if rel.startswith("Sources/"):
            rest_rel = rel[8:]
            slash = rest_rel.find("/")
            if slash > 0:
                module = rest_rel[:slash]
                lines = data.split(b"\n")
                if lines and lines[-1] == b"":
                    lines.pop()
                in_decl = False
                kind = ""
                name = ""
                start = 0
                fnr = 0
                for line in lines:
                    fnr += 1
                    if in_decl:
                        if line.startswith(b"}"):
                            k = f"{module}/{name}"
                            if kind == "decl":
                                declared.add(k)
                            total[k] = total.get(k, 0) + (fnr - start + 1)
                            in_decl = False
                        continue
                    if not line:
                        continue
                    c0 = line[0]
                    if c0 != 64 and not (97 <= c0 <= 122):
                        continue
                    rest = line
                    while True:
                        m = MOD_PREFIX_RE.match(rest)
                        if m is None:
                            break
                        rest = rest[m.end():]
                    dm = DECL_HEAD_RE.match(rest)
                    if dm is not None:
                        kind = "ext" if dm.group(1) == b"extension" else "decl"
                        name = dm.group(2).decode("ascii")
                        start = fnr
                        opens = line.count(b"{")
                        closes = line.count(b"}")
                        if opens > 0 and opens == closes:
                            k = f"{module}/{name}"
                            if kind == "decl":
                                declared.add(k)
                            total[k] = total.get(k, 0) + 1
                        else:
                            in_decl = True
    return rows, declared, total

def usable_cpus():
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1

workers = min(usable_cpus(), 8)
if len(dedup) >= 128 and workers >= 2 and sys.platform != "win32" and threading.active_count() == 1:
    chunk = max(32, (len(dedup) + workers * 4 - 1) // (workers * 4))
    batches = [dedup[i:i + chunk] for i in range(0, len(dedup), chunk)]
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        parts = [work(dedup)]
    else:
        try:
            parts = pool.map(work, batches)
            pool.close()
            pool.join()
        except BaseException:
            pool.terminate()
            pool.join()
            raise
else:
    parts = [work(dedup)]

out = []
declared_all = set()
total_all = {}
for rows, decls, tots in parts:
    out.extend(rows)
    declared_all.update(decls)
    for k, v in tots.items():
        total_all[k] = total_all.get(k, 0) + v
for k, v in total_all.items():
    if k in declared_all:
        out.append(f"swift-type\t{k}\t{v}\t0\t{stl}\t0\n")
sys.stdout.write("".join(out))
'
}
measure_swift_part() {
  local root="$1" repo="$2"
  [[ -d "$root" ]] || return 0
  if [[ -z "$files" ]]; then
    measure_swift_files "$root" "$repo" 1
  else
    measure_swift_files "$root" "$repo" 0 < <(
      swift_files "$root" "$repo"
      if [[ -d "$root/Sources" ]] && [[ -n "$(type_dirs "$root" "$repo")" ]]; then
        type_dirs "$root" "$repo" | tr '\n' '\0' | xargs -0 -I{} find {} -name '*.swift' -print0 2>/dev/null
      fi
    )
  fi
}
measure_rust_part() {
  local repo="$1" rev="${2:-}"
  count_rows rust-file "$repo/" < <(if [[ -n "$rev" ]]; then git -C "$script_repo" ls-tree -r --name-only "$rev" -- cmux-tui; else git -C "$repo" ls-files 'cmux-tui/*.rs'; fi \
    | grep -E '\.rs$' | grep -vE '^cmux-tui/(vendor/|bindings/rust/src/generated/)' | in_files | tr '\n' '\0')
}
swift_tmp=""
rust_tmp=""
measure() {
  local root="$1" repo="$2" rev="${3:-}"
  if (( check_swift && check_rust )) && [[ -z "$files" ]]; then
    # Run Swift and Rust scans concurrently on full-repo invocations; preserve deterministic output order.
    local pid_s pid_r rc_s=0 rc_r=0
    swift_tmp="$(mktemp)"
    rust_tmp="$(mktemp)"
    measure_swift_part "$root" "$repo" > "$swift_tmp" &
    pid_s=$!
    measure_rust_part "$repo" "$rev" > "$rust_tmp" &
    pid_r=$!
    wait "$pid_s" || rc_s=$?
    wait "$pid_r" || rc_r=$?
    if (( rc_s || rc_r )); then
      rm -f "$swift_tmp" "$rust_tmp"
      swift_tmp="" rust_tmp=""
      return $(( rc_s ? rc_s : rc_r ))
    fi
    cat "$swift_tmp" "$rust_tmp"
    rm -f "$swift_tmp" "$rust_tmp"
    swift_tmp="" rust_tmp=""
    return 0
  fi
  (( check_swift )) && measure_swift_part "$root" "$repo"
  (( check_rust )) && measure_rust_part "$repo" "$rev"
  return 0
}

measurements="$(mktemp)"
base_measurements="$(mktemp)"
base_manifest=""
cleanup() { rm -f "$measurements" "$base_measurements" ${base_manifest:+"$base_manifest"} ${swift_tmp:+"$swift_tmp"} ${rust_tmp:+"$rust_tmp"}; }
trap cleanup EXIT
script_repo="$repo"
measure "$root" "$repo" > "$measurements"

# 3. Compare against the baseline, and with --base against REF's measurements
# (ARGV[2]; empty until it is measured). A swift-file row's fns is its type count.
[[ -f "$baseline" ]] || : > "$baseline"
evaluate() { # scoped (0 or 1) -> report lines
  awk -F'\t' -v update="$update" -v only="$only" -v scoped="$1" -v filescoped="${files:+1}" -v slack="$slack" '
  # The warning tier: within the hard ceiling (allowance + slack% of the budget) a
  # failure is ratchet debt (WARN); over it, the failure names the ceiling.
  function verdict(kind, key, msg, lines, fns, allow_l, allow_f, llim, flim,   cl, cf) {
    if (slack <= 0) { printf "FAIL\t%s\t%s\t%s\n", kind, key, msg; return }
    cl = allow_l + int(llim * slack / 100); cf = allow_f + int(flim * slack / 100)
    if (lines <= cl && (flim <= 0 || fns <= cf)) printf "WARN\t%s\t%s\t%s\n", kind, key, msg
    else printf "FAIL\t%s\t%s\t%s (over the hard ceiling of %d lines%s)\n", kind, key, msg, cl, (flim > 0 ? sprintf(", %d fns", cf) : "")
  }
  FILENAME == ARGV[1] {
    if ($0 ~ /^#/ || NF < 4) next
    if (only == "swift" && $1 != "swift-type") next
    if (only == "rust" && $1 != "rust-file") next
    base_lines[$1 "\t" $2] = $3; base_fns[$1 "\t" $2] = $4
    next
  }
  FILENAME == ARGV[2] {
    was_lines[$1 "\t" $2] = $3; was_fns[$1 "\t" $2] = $4
    next
  }
  $1 == "swift-file" {
    # Absolute limits: lines (and, outside tests, top-level types) per Swift file.
    key = $1 "\t" $2; lines = $3; types = $4; limit = $5; tlimit = $6
    if (lines > limit) {
      if (scoped && (key in was_lines) && was_lines[key] >= lines)
        printf "NOTE\t%s has %d lines (limit %d), over budget on the base too; this change did not grow it\n", $2, lines, limit
      else
        verdict("swift-file", $2, sprintf("god file: %s has %d lines (limit %d)", $2, lines, limit), lines, 0, limit, 0, limit, 0)
    }
    if (tlimit > 0 && types > tlimit) {
      if (scoped && (key in was_fns) && was_fns[key] >= types)
        printf "NOTE\t%s declares %d top-level types (limit %d), over budget on the base too\n", $2, types, tlimit
      else
        printf "FAIL\tswift-file\t%s\tgod file: %s declares %d top-level types (limit %d)\n", $2, $2, types, tlimit
    }
    next
  }
  {
    key = $1 "\t" $2; lines = $3; fns = $4; llim = $5; flim = $6
    # --base: an entry this change did not grow is the base'"'"'s, never this change'"'"'s failure.
    kept = scoped && (key in was_lines) && lines <= was_lines[key] && fns <= was_fns[key]
    over = (lines > llim) || (flim > 0 && fns > flim)
    what = ($1 == "swift-type") ? "god type" : "god file"
    unit = ($1 == "swift-type") ? "type " $2 " spans" : $2 " has"
    if (!(key in base_lines)) {
      if (over && kept) {
        printf "NOTE\t%s: %d lines, %d fns, over budget on the base too; this change did not grow it\n", $2, lines, fns
      } else if (over) {
        verdict($1, $2, sprintf("%s: %s %d lines, %d fns (limit %d lines, %s fns; not in baseline: split it)", what, unit, lines, fns, llim, (flim > 0 ? flim : "no")), lines, fns, llim, flim, llim, flim)
      }
      next
    }
    seen[key] = 1
    bl = base_lines[key]; bf = base_fns[key]
    if ((lines > bl || fns > bf) && kept) {
      printf "NOTE\t%s: %d lines, %d fns, over its baseline on the base too; this change did not grow it\n", $2, lines, fns
      keep_lines[key] = bl; keep_fns[key] = bf
    } else if (lines > bl || fns > bf) {
      verdict($1, $2, sprintf("%s: %s %d lines, %d fns; baseline allows %d lines, %d fns (+%d lines, +%d fns over; move new code to a new module or type)", what, unit, lines, fns, bl, bf, (lines > bl ? lines - bl : 0), (fns > bf ? fns - bf : 0)), lines, fns, bl, bf, llim, flim)
      keep_lines[key] = bl; keep_fns[key] = bf
    } else if (!over) {
      printf "NOTE\t%s now meets the budget; run --update-baseline to drop it\n", $2
    } else {
      if (lines < bl || fns < bf) printf "NOTE\t%s shrank to %d lines, %d fns (baseline %d, %d); run --update-baseline\n", $2, lines, fns, bl, bf
      keep_lines[key] = lines; keep_fns[key] = fns
    }
  }
  END {
    if (!filescoped) for (key in base_lines) if (!(key in seen)) printf "NOTE\t%s is gone; run --update-baseline to drop it\n", key
    if (update) for (key in keep_lines) printf "KEEP\t%s\t%d\t%d\n", key, keep_lines[key], keep_fns[key]
  }
' "$baseline" "$base_measurements" "$measurements"
}
report="$(evaluate 0)"
# No here-string or here-document anywhere in this script: bash 5.1+ writes one into a pipe
# the same process reads only after the write ends. Under memory pressure macOS gives a new
# pipe a 512-byte buffer that never grows while it holds data, so a longer document (8
# --file paths: 554 bytes) blocks that write forever: safe-push and gate-run god-file steps
# hung 22 min to 3.1 h on 2026-12-02 (frf53, frf57; the stuck pipe held exactly 512 bytes).
# A pipe from another process (printf | cmd, < <(printf ...)) drains as it fills.
# scripts/cmux-next/tests/godfiles-grower.test.sh keeps it so (it fails on any `<<` here).
report_lines() { printf '%s\n' "$report"; }
has_line() { [[ $'\n'"$report" == *$'\n'"$1"$'\t'* ]]; } # a report line of that tag; no grep -q (pipefail)

# --base: measure ONLY the FAIL/WARN entries at REF directly from git objects
# (one ls-tree + one cat-file --batch stream, no archive/read-tree/checkout-index
# to disk), then keep only the failures this change caused.
if [[ -n "$base_ref" ]] && has_line FAIL; then
  if base_commit="$(git -C "$repo" rev-parse --verify --quiet "$base_ref^{commit}")"; then
    package_rel="$(pkg_rel "$root" "$repo")"
    # Files unchanged between base_commit and the working tree have identical line/fn/type
    # counts at base_commit, so copy their measurements directly instead of reading thousands
    # of unchanged base blobs via ls-tree + cat-file --batch.
    want_swift_files=""
    want_rust_files=""
    want_swift_mods=""
    base_specs=()
    base_filter_tmp="$(mktemp)"
    REPO="$repo" BASE_COMMIT="$base_commit" PKG_REL="$package_rel"     MEASUREMENTS="$measurements" BASE_OUT="$base_measurements" python3 -I -c '
import os, subprocess, sys

repo = os.environ["REPO"]
base_commit = os.environ["BASE_COMMIT"]
pkg_rel = os.environ["PKG_REL"]
pkg_prefix = f"{pkg_rel}/" if pkg_rel else ""
src_prefix = f"{pkg_prefix}Sources/"

entries = []
seen = set()
for line in sys.stdin:
    parts = line.rstrip("
").split("	")
    if len(parts) >= 3 and parts[0] in ("FAIL", "WARN"):
        k = (parts[1], parts[2])
        if k not in seen:
            seen.add(k)
            entries.append(k)

changed = None
untracked_swift = set()
try:
    env = dict(os.environ, GIT_NO_LAZY_FETCH="1")
    p = subprocess.run(
        ["git", "-C", repo, "diff", "--name-only", "-z", base_commit],
        capture_output=True, env=env,
    )
    if p.returncode == 0:
        changed = {x.decode("utf-8", "surrogateescape") for x in p.stdout.split(b" ") if x}
        if any(kind in ("swift-file", "swift-type") for kind, _ in entries):
            sw_dirs = [d for d in (f"{pkg_prefix}Sources", f"{pkg_prefix}Tests") if os.path.isdir(os.path.join(repo, d))]
            if sw_dirs:
                p2 = subprocess.run(
                    ["git", "-C", repo, "ls-files", "-z", "--others", "--", *sw_dirs],
                    capture_output=True, env=env,
                )
                if p2.returncode == 0:
                    untracked_swift = {x.decode("utf-8", "surrogateescape") for x in p2.stdout.split(b" ") if x}
                else:
                    changed = None
except OSError:
    changed = None

cur_rows = {}
if changed is not None:
    try:
        with open(os.environ["MEASUREMENTS"], "r", encoding="utf-8", errors="surrogateescape") as fh:
            for raw in fh:
                parts = raw.rstrip("
").split("	")
                if len(parts) >= 4:
                    cur_rows[(parts[0], parts[1])] = raw
    except OSError:
        changed = None

changed_swift_mods = set()
if changed is not None:
    for path in changed | untracked_swift:
        if path.startswith(src_prefix):
            sub = path[len(src_prefix):]
            slash = sub.find("/")
            if slash > 0:
                changed_swift_mods.add(sub[:slash])

unchanged_rows = []
need_base = []
for kind, key in sorted(entries):
    if changed is not None and (kind, key) in cur_rows:
        if kind == "rust-file" and key not in changed:
            unchanged_rows.append(cur_rows[(kind, key)])
            continue
        if kind == "swift-file":
            sf_path = f"{pkg_prefix}{key}"
            if sf_path not in changed and sf_path not in untracked_swift:
                unchanged_rows.append(cur_rows[(kind, key)])
                continue
        if kind == "swift-type":
            mod = key.split("/", 1)[0]
            if mod not in changed_swift_mods:
                unchanged_rows.append(cur_rows[(kind, key)])
                continue
    need_base.append((kind, key))

if unchanged_rows:
    with open(os.environ["BASE_OUT"], "w", encoding="utf-8", errors="surrogateescape") as out:
        out.writelines(unchanged_rows)
for kind, key in need_base:
    sys.stdout.write(f"{kind}	{key}
")
' < <(report_lines) > "$base_filter_tmp"
    while IFS=$'	' read -r kind key; do
      [[ -n "$kind" ]] || continue
      case "$kind" in
        swift-file)
          sf_path="${package_rel:+$package_rel/}$key"
          want_swift_files+="$sf_path"$'
'
          base_specs+=("$sf_path")
          ;;
        rust-file)
          want_rust_files+="$key"$'
'
          base_specs+=("$key")
          ;;
        swift-type)
          mod="${key%%/*}"
          want_swift_mods+="$mod"$'
'
          base_specs+=("${package_rel:+$package_rel/}Sources/$mod")
          ;;
      esac
    done < "$base_filter_tmp"
    rm -f "$base_filter_tmp"
    if (( ${#base_specs[@]} )); then
      uniq_specs=()
      while IFS= read -r spec; do
        [[ -n "$spec" ]] && uniq_specs+=("$spec")
      done < <(printf '%s\n' "${base_specs[@]}" | LC_ALL=C sort -u)
      base_manifest="$(mktemp)"
      git -C "$repo" --literal-pathspecs ls-tree -r -z "$base_commit" -- "${uniq_specs[@]}" 2>/dev/null |
        PKG_REL="$package_rel" WANT_SF="$want_swift_files" WANT_RF="$want_rust_files" WANT_MODS="$want_swift_mods" perl -e '
          use strict; use warnings;
          my $pkg = $ENV{PKG_REL};
          my $src_prefix = $pkg ne "" ? "$pkg/Sources/" : "Sources/";
          my (%sf, %rf, %mods);
          for my $x (split /\n/, ($ENV{WANT_SF} // "")) { $sf{$x} = 1 if $x ne ""; }
          for my $x (split /\n/, ($ENV{WANT_RF} // "")) { $rf{$x} = 1 if $x ne ""; }
          for my $x (split /\n/, ($ENV{WANT_MODS} // "")) { $mods{$x} = 1 if $x ne ""; }
          local $/ = "\0";
          while (my $entry = <STDIN>) {
            chomp $entry;
            my ($meta, $path) = split /\t/, $entry, 2;
            next unless defined $path && $meta =~ /^\d+ blob ([0-9a-f]+)$/;
            my $oid = $1;
            my $keep = $sf{$path} || $rf{$path};
            if (!$keep && $path =~ /\.swift$/ && index($path, $src_prefix) == 0) {
              my $sub = substr($path, length($src_prefix));
              my ($m) = split /\//, $sub, 2;
              $keep = 1 if defined $m && $mods{$m};
            }
            print "$oid\t$path\n" if $keep;
          }
        ' > "$base_manifest"
      if [[ -s "$base_manifest" ]]; then
        if [[ -n "$(promisor_remote)" ]]; then
          cut -f1 "$base_manifest" | LC_ALL=C sort -u |
            GIT_NO_LAZY_FETCH=1 git -C "$repo" cat-file --batch-check 2>/dev/null |
            awk '$2 == "missing" { print $1 }' | fetch_blobs
        fi
        cut -f1 "$base_manifest" | git -C "$repo" cat-file --batch 2>/dev/null |
          MANIFEST="$base_manifest" PKG_REL="$package_rel" \
          WANT_SF="$want_swift_files" WANT_RF="$want_rust_files" WANT_MODS="$want_swift_mods" \
          SWIFT_RE="$swift_type_re" RUST_RE="$rust_fn_re" \
          SFL=$swift_file_limit STFL=$swift_test_file_limit STL=$swift_type_limit \
          RFL=$rust_file_limit RFN=$rust_fn_limit RTFL=$rust_test_file_limit RTFN=$rust_test_fn_limit perl -e '
            use strict; use warnings;
            binmode(STDIN);
            my $pkg = $ENV{PKG_REL};
            my $swift_re = qr/$ENV{SWIFT_RE}/;
            my $rust_re = qr/$ENV{RUST_RE}/;
            my (%sf, %rf, %mods);
            for my $x (split /\n/, ($ENV{WANT_SF} // "")) { $sf{$x} = 1 if $x ne ""; }
            for my $x (split /\n/, ($ENV{WANT_RF} // "")) { $rf{$x} = 1 if $x ne ""; }
            for my $x (split /\n/, ($ENV{WANT_MODS} // "")) { $mods{$x} = 1 if $x ne ""; }
            my @paths;
            open(my $mf, "<", $ENV{MANIFEST}) or die $!;
            while (my $line = <$mf>) {
              chomp $line;
              my (undef, $path) = split /\t/, $line, 2;
              push @paths, $path;
            }
            close $mf;
            my (%declared, %total);
            for my $path (@paths) {
              my $hdr = <STDIN>;
              last unless defined $hdr;
              chomp $hdr;
              next unless $hdr =~ /^[0-9a-f]+ blob (\d+)$/;
              my $size = $1;
              my $text = "";
              my $left = $size;
              while ($left > 0) {
                my $got = read(STDIN, my $buf, $left);
                last unless $got;
                $text .= $buf;
                $left -= $got;
              }
              read(STDIN, my $nl, 1);
              my @lines = split /\n/, $text, -1;
              pop @lines if @lines && $lines[-1] eq "";
              if ($rf{$path}) {
                my $nlines = ($text =~ tr/\n//);
                my $count = grep { /$rust_re/ } @lines;
                my ($limit, $climit) = ($path =~ m{/(tests|benches|examples)/} || $path =~ m{(^|/|_)tests\.rs$})
                  ? ($ENV{RTFL}, $ENV{RTFN}) : ($ENV{RFL}, $ENV{RFN});
                printf "rust-file\t%s\t%d\t%d\t%d\t%d\n", $path, $nlines, $count, $limit, $climit;
              }
              if ($sf{$path}) {
                my $pkg_prefix = $pkg ne "" ? "$pkg/" : "";
                my $rel = ($pkg_prefix ne "" && index($path, $pkg_prefix) == 0) ? substr($path, length($pkg_prefix)) : $path;
                my $nlines = ($text =~ tr/\n//);
                my $count = grep { /$swift_re/ } @lines;
                my ($limit, $climit) = $path =~ m{(?:^|/)Tests/} ? ($ENV{STFL}, 0) : ($ENV{SFL}, 3);
                printf "swift-file\t%s\t%d\t%d\t%d\t%d\n", $rel, $nlines, $count, $limit, $climit;
              }
              my $src_prefix = $pkg ne "" ? "$pkg/Sources/" : "Sources/";
              if ($path =~ /\.swift$/ && index($path, $src_prefix) == 0) {
                my $sub = substr($path, length($src_prefix));
                my ($module) = split /\//, $sub, 2;
                if (defined $module && $mods{$module}) {
                  my ($in_decl, $kind, $name, $start, $fnr) = (0, "", "", 0, 0);
                  for my $line (@lines) {
                    $fnr++;
                    if ($in_decl) {
                      if ($line =~ /^\}/) {
                        my $k = "$module/$name";
                        $declared{$k} = 1 if $kind eq "decl";
                        $total{$k} += ($fnr - $start + 1);
                        $in_decl = 0;
                      }
                      next;
                    }
                    next if $line !~ /^[\@a-z]/;
                    my $rest = $line;
                    while ($rest =~ s/^(\@[A-Za-z_]+(?:\([^)]*\))?|public|internal|package|fileprivate|private|final|nonisolated|indirect|open) +//) {}
                    if ($rest =~ /^(class|struct|enum|actor|protocol|extension) +([A-Za-z_][A-Za-z0-9_]*)/) {
                      $kind = ($1 eq "extension") ? "ext" : "decl";
                      $name = $2;
                      $start = $fnr;
                      my $opens = ($line =~ tr/{//);
                      my $closes = ($line =~ tr/}//);
                      if ($opens > 0 && $opens == $closes) {
                        my $k = "$module/$name";
                        $declared{$k} = 1 if $kind eq "decl";
                        $total{$k} += 1;
                      } else {
                        $in_decl = 1;
                      }
                    }
                  }
                }
              }
            }
            for my $k (keys %total) {
              printf "swift-type\t%s\t%d\t0\t%d\t0\n", $k, $total{$k}, $ENV{STL} if $declared{$k};
            }
          ' >> "$base_measurements"
      fi
    fi
    report="$(evaluate 1)"
  else
    echo "::warning::--base $base_ref is not a commit here; checking every file"
  fi
fi


# Each Rust failure names the commit that pushed the file over its allowance
# (the oldest commit of the newest run of over-budget versions), so an agent
# can tell a failure it caused from one already on the branch. Everything is
# measured in this checkout's tree; history needs a non-shallow clone.
allowance() { # kind key -> "lines fns" from the baseline, else the budget
  local found
  found="$(awk -F'\t' -v k="$1" -v p="$2" '$1==k && $2==p {print $3, $4; exit}' "$baseline")"
  if [[ -n "$found" ]]; then echo "$found"
  elif [[ "$2" =~ /(tests|benches|examples)/ || "$2" =~ (^|/|_)tests\.rs$ ]]; then echo "$rust_test_file_limit $rust_test_fn_limit"
  else echo "$rust_file_limit $rust_fn_limit"; fi
}
blob_counts() { # stdin: one REV:PATH per line -> one "lines fns" per line, "0 0" for a missing blob
  # One git cat-file stream for every revision. Before, each revision cost two git show
  # processes plus wc and grep, about 7 min on feat-cmux-next's ~200 over-ceiling Rust
  # files (job 140329138064, 2026-11-27). lines is wc -l's count, fns grep -cE's.
  local specs
  specs="$(mktemp)"
  cat > "$specs"
  prefetch_blobs < "$specs"
  git -C "$repo" cat-file --batch < "$specs" | GODFILES_FN_RE="$rust_fn_re" LC_ALL=C awk '
    BEGIN { re = ENVIRON["GODFILES_FN_RE"] }
    function done_blob() { print lines, fns; inblob = 0 }
    !inblob {
      if (skip && $0 == "") { skip = 0; next }
      skip = 0
      if ($NF == "missing" || $NF == "ambiguous") { print "0 0"; next }
      left = $3 + 0; lines = 0; fns = 0
      if (left == 0) { print "0 0"; skip = 1; next }
      inblob = 1; next
    }
    {
      n = length($0) + 1
      if ($0 ~ re) fns++
      if (n <= left) { lines++; left -= n; if (left == 0) { done_blob(); skip = 1 } }
      else done_blob()
    }'
  rm -f "$specs"
}
prefetch_blobs() { # stdin: one REV:PATH per line; fetch the blobs a blobless clone lacks in one fetch
  # In a partial clone each blob cat-file --batch lacks is its own lazy fetch, one pack each: 1277 packs/h and
  # 1035 packs in one lane VM's cmux mirror (2026-11-29). Trees are local, so one rev-list per path (lazy
  # fetch off) names the missing blob ids, and one fetch writes one pack. A full clone skips all of it.
  # The promisor remote is whichever remote the blobless fetch came from: origin in a clone,
  # pr-head in agent-preflight's checkout. Asking for origin alone skipped the prefetch there.
  if [[ -z "$(promisor_remote)" ]]; then
    cat > /dev/null
    return 0
  fi
  local path ids
  local -a revs
  ids="$(LC_ALL=C awk '{ i = index($0, ":"); if (i) print substr($0, i + 1) "\t" substr($0, 1, i - 1) }' |
    LC_ALL=C sort | {
      path="" revs=()
      while IFS=$'\t' read -r p rev; do
        if [[ "$p" != "$path" && -n "$path" ]]; then
          GIT_NO_LAZY_FETCH=1 git -C "$repo" --literal-pathspecs rev-list --objects --missing=print --no-walk \
            "${revs[@]}" -- "$path" 2>/dev/null || true
          revs=()
        fi
        path="$p" revs+=("$rev")
      done
      if [[ -n "$path" ]]; then
        GIT_NO_LAZY_FETCH=1 git -C "$repo" --literal-pathspecs rev-list --objects --missing=print --no-walk \
          "${revs[@]}" -- "$path" 2>/dev/null || true
      fi
    } | sed -n 's/^?//p' | LC_ALL=C sort -u)"
  [[ -n "$ids" ]] || return 0
  printf '%s\n' "$ids" | fetch_blobs
}
grower() { # key allowed_lines allowed_fns
  local key="$1" allow_lines="$2" allow_fns="$3" commit culprit="" i pair
  local -a commits=() counts=()
  if [[ "$(git -C "$repo" rev-parse --is-shallow-repository 2>/dev/null)" == true ]]; then
    echo "unknown in a shallow checkout; run the check in a full clone"
    return
  fi
  # bash 3.2 (macOS /bin/bash) has no mapfile or associative arrays.
  while IFS= read -r commit; do commits+=("$commit"); done < <(printf '%s\n' "$history" | awk -F'\t' -v k="$key" '$1 == k { print $2 }')
  while IFS= read -r commit; do counts+=("$commit"); done < <({
    printf 'HEAD:%s\n' "$key"
    for commit in ${commits[@]+"${commits[@]}"}; do printf '%s:%s\n' "$commit" "$key"; done
  } | blob_counts)
  pair="${counts[0]:-0 0}"; lines="${pair% *}" fns="${pair#* }"
  if (( lines <= allow_lines && fns <= allow_fns )); then
    echo "uncommitted changes in this checkout"
    return
  fi
  for (( i = 0; i < ${#commits[@]}; i++ )); do
    pair="${counts[i + 1]:-0 0}"; lines="${pair% *}" fns="${pair#* }"
    if (( lines > allow_lines || fns > allow_fns )); then culprit="${commits[i]}"; else break; fi
  done
  if [[ -n "$culprit" ]]; then
    git -C "$repo" log -1 --format='%h %an %ad: %s' --date=short "$culprit"
  else
    echo "unknown"
  fi
}
# Warning tier: ratchet debt annotations; they never fail the check.
while IFS=$'\t' read -r _ _ _ message; do
  echo "::warning title=ratchet debt::$message"
done < <(report_lines | grep '^WARN' || true)
blame_keys=()
if [[ "${GODFILES_NO_BLAME:-0}" != 1 ]]; then
  while IFS= read -r key; do [[ -n "$key" ]] && blame_keys+=("$key"); done < <(report_lines | awk -F'\t' '$1 == "FAIL" && $2 == "rust-file" { print $3 }' | LC_ALL=C sort -u)
fi
culprit_map=""
if (( ${#blame_keys[@]} )); then
  if [[ "$(git -C "$repo" rev-parse --is-shallow-repository 2>/dev/null)" == true ]]; then
    culprit_map="$(for k in "${blame_keys[@]}"; do printf '%s\tunknown in a shallow checkout; run the check in a full clone\n' "$k"; done)"
  else
    # One early-stopping history walk for all failing Rust files, one batched blob prefetch,
    # one git cat-file --batch stream, and one git log --no-walk for all unique culprits.
    hist_tmp="$(mktemp)"
    specs_tmp="$(mktemp)"
    REPO="$repo" python3 -I -c '
import os, subprocess, sys

repo = os.environ["REPO"]
keys = sys.argv[1:]
want = set(keys)
counts = {k: 0 for k in want}
done = 0
total = len(want)
proc = subprocess.Popen(
    ["git", "-C", repo, "log", "--format=@%H", "--name-only", "--cc", "--no-renames", "HEAD", "--", *keys],
    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
)
assert proc.stdout is not None
commit = ""
try:
    for raw in proc.stdout:
        line = raw.rstrip(b"\n").decode("utf-8", "surrogateescape")
        if line.startswith("@"):
            commit = line[1:]
            continue
        if line in want and counts[line] < 40:
            counts[line] += 1
            sys.stdout.write(f"{line}\t{commit}\n")
            if counts[line] == 40:
                done += 1
                if done == total:
                    proc.terminate()
                    break
finally:
    proc.stdout.close()
    proc.wait()
' "${blame_keys[@]}" > "$hist_tmp"
    {
      for k in "${blame_keys[@]}"; do printf 'HEAD:%s\n' "$k"; done
      awk -F'\t' '{ print $2 ":" $1 }' "$hist_tmp"
    } > "$specs_tmp"
    prefetch_blobs < "$specs_tmp"
    culprit_map="$(git -C "$repo" cat-file --batch < "$specs_tmp" | \
      REPO="$repo" BASELINE="$baseline" HIST="$hist_tmp" SPECS="$specs_tmp" \
      RFL=$rust_file_limit RFN=$rust_fn_limit RTFL=$rust_test_file_limit RTFN=$rust_test_fn_limit python3 -I -c '
import os, re, subprocess, sys

repo = os.environ["REPO"]
baseline_path = os.environ["BASELINE"]
rfl = int(os.environ["RFL"]); rfn = int(os.environ["RFN"])
rtfl = int(os.environ["RTFL"]); rtfn = int(os.environ["RTFN"])
RUST_RE = re.compile(rb"^[ \t\r\f\v]*(?:pub(?:\([a-z:_ ]+\))? +)?(?:default +)?(?:const +)?(?:async +)?(?:unsafe +)?(?:extern +\"[A-Za-z]+\" +)?fn +[A-Za-z_]", re.M)
RUST_TEST_DIR = re.compile(r"/(?:tests|benches|examples)/")
RUST_TEST_FILE = re.compile(r"(?:^|/|_)tests\.rs$")

base_allow = {}
if os.path.isfile(baseline_path):
    with open(baseline_path, "r", encoding="utf-8", errors="surrogateescape") as fh:
        for raw in fh:
            parts = raw.rstrip("\n").split("\t")
            if len(parts) >= 4 and parts[0] == "rust-file":
                base_allow[parts[1]] = (int(parts[2]), int(parts[3]))

def allowance(key):
    if key in base_allow:
        return base_allow[key]
    if RUST_TEST_DIR.search(key) or RUST_TEST_FILE.search(key):
        return rtfl, rtfn
    return rfl, rfn

keys = sys.argv[1:]
commits_by_key = {k: [] for k in keys}
with open(os.environ["HIST"], "r", encoding="utf-8", errors="surrogateescape") as fh:
    for raw in fh:
        parts = raw.rstrip("\n").split("\t")
        if len(parts) == 2 and parts[0] in commits_by_key:
            commits_by_key[parts[0]].append(parts[1])

with open(os.environ["SPECS"], "r", encoding="utf-8", errors="surrogateescape") as fh:
    specs = [line.rstrip("\n") for line in fh if line.rstrip("\n")]

buf = sys.stdin.buffer
spec_counts = {}
for spec in specs:
    hdr = buf.readline()
    if not hdr:
        break
    parts = hdr.rstrip(b"\r\n").split()
    if not parts or parts[-1] in (b"missing", b"ambiguous") or len(parts) < 3:
        spec_counts[spec] = (0, 0)
        continue
    size = int(parts[2])
    data = buf.read(size) if size > 0 else b""
    buf.read(1)
    nlines = data.count(b"\n")
    nfns = len(RUST_RE.findall(data)) if b"fn " in data else 0
    spec_counts[spec] = (nlines, nfns)

culprits = {}
need_fmt = []
seen_sha = set()
for k in keys:
    al, af = allowance(k)
    hl, hf = spec_counts.get(f"HEAD:{k}", (0, 0))
    if hl <= al and hf <= af:
        culprits[k] = ("msg", "uncommitted changes in this checkout")
        continue
    culprit = ""
    for sha in commits_by_key[k]:
        cl, cf = spec_counts.get(f"{sha}:{k}", (0, 0))
        if cl > al or cf > af:
            culprit = sha
        else:
            break
    if culprit:
        culprits[k] = ("sha", culprit)
        if culprit not in seen_sha:
            seen_sha.add(culprit)
            need_fmt.append(culprit)
    else:
        culprits[k] = ("msg", "unknown")

sha_desc = {}
if need_fmt:
    p = subprocess.run(
        ["git", "-C", repo, "log", "--no-walk", "--format=%H\t%h %an %ad: %s", "--date=short", *need_fmt],
        capture_output=True, text=True, errors="surrogateescape",
    )
    for line in p.stdout.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2:
            sha_desc[parts[0]] = parts[1]

for k in keys:
    tag, val = culprits[k]
    desc = sha_desc.get(val, "unknown") if tag == "sha" else val
    sys.stdout.write(f"{k}\t{desc}\n")
' "${blame_keys[@]}")"
    rm -f "$hist_tmp" "$specs_tmp"
  fi
fi
if has_line FAIL; then
  while IFS=$'\t' read -r _ kind key message; do
    # GODFILES_NO_BLAME=1 (the post-edit hook) skips the history walk above and the blob reads.
    if [[ "$kind" == rust-file && "${GODFILES_NO_BLAME:-0}" != 1 ]]; then
      desc="$(printf '%s\n' "$culprit_map" | awk -F'\t' -v k="$key" '$1 == k { print $2; exit }')"
      echo "$message [grown past it by: ${desc:-unknown}]"
    else
      echo "$message"
    fi
  done < <(report_lines | grep '^FAIL')
  status=1
fi
if (( update )); then
  if (( status != 0 )); then
    echo "not updating $baseline: fix the failures above first"
    exit "$status"
  fi
  {
    echo "# Ratchet for scripts/cmux-next/check-no-godfiles.sh: entries over budget that may only shrink."
    echo "# kind<TAB>key<TAB>lines<TAB>fns. Regenerate with --update-baseline (lowers only)."
    report_lines | grep '^KEEP' | cut -f2- | sort
  } > "$baseline"
  echo "updated $baseline"
elif has_line NOTE; then
  report_lines | grep '^NOTE' | cut -f2-
fi
exit $status
