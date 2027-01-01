#!/usr/bin/env bash
# The workspace half of the R2 cargo cache for the cmux-tui package legs that run off Blacksmith
# (.github/workflows/cmux-tui-build-package.yml): what a build added on top of the dependency entry
# (`Key the cargo build in R2`), saved per commit, so the next leg rebuilds only what its commit changed.
#
# usage: scripts/ci/cargo-target-delta.sh apply TARGET OVERLAY STAMP TRIPLE
#        scripts/ci/cargo-target-delta.sh pack  TARGET STAMP OUT TRIPLE
#
# Why: the dependency entry is stripped of the workspace's own output (scripts/ci/cargo_target_strip.py),
# and a cmux-runner-pool runner has no sticky disk (scripts/ci/machine-channel-warm-target.sh mounts one
# on Blacksmith only), so every pool leg compiled the whole workspace. aarch64-apple-darwin on Linux,
# job 139565194555 (2026-11-25, cmux-runner-pool-e1c-0137-3): "warm target: miss (no sticky disk
# mounted ...)", cargo group 1 1462 s, of it acpmux 778 s, cmux-tui-core 637 s and ghostty-vt-sys's zig
# build 205 s, before the 448 s fat-LTO link. That leg is the nightly tree's critical path
# (cmuxterm-hq goals/nightly-30min.md). A per-runner kept target (scripts/ci/pool-warm-target.sh) does
# not fit: the fat darwin target is ~39 GB, a pool VM runs 4 runners on 200 GB, and a leg lands on a
# random one of hundreds of runners, so it would almost never find its own tree.
#
# apply (after the dependency entry is restored into TARGET; OVERLAY is the newest delta restored from R2,
# possibly empty): copies OVERLAY into TARGET with its mtimes, lists what it copied next to STAMP, gives
# every source whose bytes equal the ones the delta's build saw its recorded mtime back
# (scripts/blacksmith-testbox-source-mtimes.py, as the sticky disk does), then touches STAMP. A changed
# file keeps its fresh mtime, so Cargo rebuilds it and its dependents: correctness never depends on the
# delta. With an empty OVERLAY it only touches STAMP (cold workspace build, as before).
#
# pack (after "Stage binary" and the uploads, before the dependency strip): OUT gets hard links of every
# file under TARGET written after STAMP (or, under incremental/, linked after it) plus every file apply copied (a crate Cargo found fresh is not
# rewritten, and the next leg needs it too), the source mtimes of this checkout and the commit. OUT is
# then saved to R2 under a per-commit key; its archive is the delta against the dependency entry, never
# a delta of a delta.
#
# The CPU fingerprint is pinned to TRIPLE as machine-channel-warm-target.sh pins it: the build output is
# for an explicit zig -Dtarget, so it is valid on every pool host; TRIPLE host keeps the real CPU.
# scripts/ci/tests/cargo-target-delta.test.sh.
set -euo pipefail

usage() {
  echo "usage: $0 apply TARGET OVERLAY STAMP TRIPLE | pack TARGET STAMP OUT TRIPLE" >&2
  exit 2
}
(($# == 5)) || usage
command=$1
case "$command" in
  apply) target=$2 overlay=$3 stamp=$4 triple=$5 ;;
  pack) target=$2 stamp=$3 out=$4 triple=$5 ;;
  *) usage ;;
esac
[[ "$triple" == host || "$triple" =~ ^[a-z0-9_]+-[a-z0-9_-]+$ ]] || { echo "invalid triple: $triple" >&2; exit 2; }

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mtimes="$repo/scripts/blacksmith-testbox-source-mtimes.py"
manifest_name=.cmux-testbox-source-mtimes.tsv
source_name=.cargo-target-delta-source
list="$stamp.list"

# TRIPLE host (the cmux-next fast tier builds for the machine it runs on) keeps this machine's CPU: apply
# then drops the native-CPU build output another CPU made (blacksmith-testbox-source-mtimes.py), as the
# pool warm target does.
if [[ "$triple" != host ]]; then
  cpuinfo="${RUNNER_TEMP:-/tmp}/cargo-target-delta-cpu-$triple"
  printf 'model name\t: zig -Dtarget=%s\nflags\t: %s\n' "$triple" "$triple" > "$cpuinfo"
  export CMUX_TESTBOX_CPUINFO="$cpuinfo"
fi

# Hard links where TARGET and the other tree share a filesystem (both under the workspace),
# APFS clonefile on macOS, else copies.
copy_tree() { # <from> <to>: every entry, mtimes kept
  cp -a --link --remove-destination "$1/." "$2/" 2>/dev/null \
    || cp -c -a "$1/." "$2/" 2>/dev/null \
    || cp -a --remove-destination "$1/." "$2/"
}

apply() {
  mkdir -p "$target" "$(dirname "$stamp")"
  : > "$list"
  if [[ -d "$overlay" && ! -L "$overlay" && -f "$overlay/$manifest_name" && ! -L "$overlay/$manifest_name" ]]; then
    # Overlap listing $overlay (read-only -> $list) with hardlinking $overlay into $target.
    local find_pid="" find_rc=0 rm_pid="" mtimes_rc=0
    (cd "$overlay" && find . \( -type f -o -type l \) ! -name "$manifest_name" ! -name "$source_name" -printf '%P\n') > "$list" &
    find_pid=$!
    copy_tree "$overlay" "$target"
    wait "$find_pid" || find_rc=$?
    (( find_rc == 0 )) || return "$find_rc"
    echo "cargo delta: hit, $(wc -l < "$list") files built from $(head -c 40 "$overlay/$source_name" 2>/dev/null | tr -cd '0-9a-f')"
    # Overlap deleting the 77k-file $overlay scratch tree with restoring repo source mtimes
    # from $target/$manifest_name (preserves exact CPU-mismatch drop semantics on $target).
    rm -rf -- "$overlay" &
    rm_pid=$!
    python3 -I "$mtimes" restore "$repo" "$target/$manifest_name" || mtimes_rc=$?
    wait "$rm_pid" || true
    (( mtimes_rc == 0 )) || return "$mtimes_rc"
  else
    echo "cargo delta: miss (no delta restored); the workspace crates build cold"
    [[ -z "$overlay" || ! -d "$overlay" ]] || rm -rf -- "$overlay"
  fi
  rm -f -- "$target/$manifest_name" "$target/$source_name"
  # Last: whatever the build writes from here on is newer than STAMP.
  touch "$stamp"
}

# Keeps only the newest session directory (and its .lock) of each crate's incremental cache in FILES.
# rustc loads the newest finalized session, s-<base36 time>-<random>-<svh>, and none older; the older
# ones still sat in the target (the one apply copied, and one per build since), and the hard-link rule above
# packed each whole. Machine channel run 46087046243 (2026-11-28, x86_64-unknown-linux-musl): of the
# delta's 21333 MiB, 6585 MiB were such older sessions (acpmux alone kept two of 2773 MiB each), an
# 8.17 GB archive that took 107 s to restore. A session still being written ends in -working and is
# never the one the next build reads, so it is dropped too.
drop_stale_sessions() { # <file list, one path per line, sorted>
  awk '
    # Only names in rustc'"'"'s shape (s-<time>-<random>-<svh|working>, s-<time>-<random>.lock) count;
    # anything else passes through untouched.
    function session_of(path,   rest, name) {
      if (!match(path, /\/incremental\/[^\/]+\/s-[^\/]+/)) return ""
      rest = substr(path, RSTART, RLENGTH)
      name = rest; sub(/.*\//, "", name)
      if (name !~ /^s-[0-9a-z]+-[0-9a-z]+(-[0-9a-z]+|\.lock)$/) return ""
      return rest
    }
    {
      line[NR] = $0
      s = session_of($0)
      if (s == "") next
      crate = s; sub(/\/s-[^\/]*$/, "", crate)
      prefix = substr($0, 1, index($0, s) - 1) crate
      name = s; sub(/.*\/s-/, "s-", name)
      if (name ~ /\.lock$/ || name ~ /-working$/) next
      id = name; sub(/^s-/, "", id)
      split(id, part, "-")
      stamp = part[1]
      key = prefix
      if (!(key in newest) || length(stamp) > length(newest_stamp[key]) \
          || (length(stamp) == length(newest_stamp[key]) && stamp > newest_stamp[key])) {
        newest[key] = part[1] "-" part[2]
        newest_stamp[key] = stamp
      }
    }
    END {
      for (i = 1; i <= NR; i++) {
        p = line[i]
        s = session_of(p)
        if (s == "") { print p; continue }
        crate = s; sub(/\/s-[^\/]*$/, "", crate)
        key = substr(p, 1, index(p, s) - 1) crate
        name = s; sub(/.*\/s-/, "", name); sub(/\.lock$/, "", name)
        split(name, part, "-")
        if ((key in newest) && part[1] "-" part[2] == newest[key] && name !~ /-working$/) print p
      }
    }
  ' "$1" > "$1.kept"
  mv -f "$1.kept" "$1"
}

# CARGO_DELTA_UNITS (space-separated files of `cargo --message-format=json` output from this run's builds): of the
# files apply copied, keep only those of a unit some build here used, built or found fresh. A unit is its 16-hex hash
# (.fingerprint/<pkg>-<hash>/, deps/<name>-<hash>.*, build/<pkg>-<hash>/), the same hash the paths in Cargo's
# compiler-artifact and build-script-executed lines carry. Without it every unit any earlier seed built came along
# for good: Cargo never deletes a unit whose hash moved, and pack re-packed every applied file. The clippy seed for
# inputs a0882faa25fd00a7 grew to 12,197 units (4,831 of them acpmux's: 13 hashes of each of its 376 targets),
# 83,833 files, 3.6 GB; its readers spent 190-222 s restoring it (compile jobs 142293025300, 142353378988,
# 2026-12-01) against 32 s for a one-generation 18,919-file delta (142351221136). A file outside any unit is kept,
# and with no usable list nothing is dropped: a unit left out only costs a reader a rebuild, never correctness.
keep_used_units() { # stdin: applied paths; stdout: the kept ones
  local -a sources=()
  local f
  for f in ${CARGO_DELTA_UNITS:-}; do [[ -f "$f" && ! -L "$f" ]] && sources+=("$f"); done
  if (( ${#sources[@]} == 0 )); then cat; return 0; fi
  python3 -I -c '
import json, re, sys
HASH = re.compile(r"-([0-9a-f]{16})(?=[./]|$)")
UNIT = re.compile(r"(?:^|/)(?:\.fingerprint|build|incremental)/[^/]+-([0-9a-f]{16})(?:/|$)"
                  r"|(?:^|/)(?:deps|examples)/[^/]*-([0-9a-f]{16})(?:\.[^/]*)?$")
used = set()
for source in sys.argv[1:]:
    with open(source, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if not line.startswith("{"):
                continue
            try:
                item = json.loads(line)
            except ValueError:
                continue
            if not isinstance(item, dict) or item.get("reason") not in ("compiler-artifact", "build-script-executed"):
                continue
            paths = list(item.get("filenames") or []) + [item.get("executable") or "", item.get("out_dir") or ""]
            for path in paths:
                if isinstance(path, str):
                    used.update(HASH.findall(path))
dropped = 0
units = set()
for path in sys.stdin:
    path = path.rstrip("\n")
    match = UNIT.search(path)
    unit = match and (match.group(1) or match.group(2))
    if used and unit and unit not in used:
        dropped += 1
        units.add(unit)
        continue
    print(path)
if used:
    print(f"cargo delta: this run used {len(used)} units; left out {dropped} applied files of {len(units)} units it did not use",
          file=sys.stderr)
else:
    print("cargo delta: CARGO_DELTA_UNITS named no unit; every applied file kept", file=sys.stderr)
' "${sources[@]}"
}

pack() {
  if [[ ! -f "$stamp" ]]; then
    echo "cargo delta: no stamp $stamp (apply did not run); nothing packed"
    return 0
  fi
  if [[ ! -d "$target" ]]; then
    echo "cargo delta: no $target$([[ ! -L "$target" ]] || echo " (a link to the missing $(readlink "$target"))"); nothing packed"
    return 0
  fi
  rm -rf -- "$out"
  mkdir -p "$out"
  local files="$out.files" mtimes_pid="" rev_pid="" mtimes_rc=0
  # Overlap recording repo source mtimes & HEAD SHA with scanning/hardlinking $target into $out:
  # $files explicitly excludes $manifest_name and $source_name so there is zero path overlap.
  python3 -I "$mtimes" record "$repo" "$out/$manifest_name" &
  mtimes_pid=$!
  (git -C "$repo" rev-parse HEAD > "$out/$source_name" 2>/dev/null || true) &
  rev_pid=$!
  {
    # rustc's incremental cache hard-links every codegen unit it reuses into a new session directory
    # (target/<triple>/release/incremental/<crate>/s-*), keeping the old mtime: -cnewer (the link
    # changed its ctime) keeps them, or the next leg would find the session missing them and
    # recompile those units. acpmux 2026-11-27: 16 of the session's 20 files were linked, 4 written.
    (cd "$target" && find . \( -type f -o -type l \) \( -newer "$stamp" -o \( -path '*/incremental/*' -cnewer "$stamp" \) \) -printf '%P\n')
    [[ ! -f "$list" ]] || while IFS= read -r path; do
      [[ -n "$path" && ( -f "$target/$path" || -L "$target/$path" ) ]] && printf '%s\n' "$path"
    done < "$list" | keep_used_units
  } | grep -v -x -e "$manifest_name" -e "$source_name" -e '.cmux-testbox-cpu' | sort -u > "$files" || true
  drop_stale_sessions "$files"
  if [[ -s "$files" ]]; then
    (cd "$target" && tr '\n' '\0' < "$files" | xargs -0 -r cp -a --parents --link -t "$out" 2>/dev/null) \
      || (cd "$target" && tr '\n' '\0' < "$files" | xargs -0 -r cp -a --parents --remove-destination -t "$out")
  fi
  wait "$mtimes_pid" || mtimes_rc=$?
  wait "$rev_pid" || true
  (( mtimes_rc == 0 )) || { rm -f -- "$files"; return "$mtimes_rc"; }
  local du_out="" du_target="" du1="$out.du1" du2="$out.du2"
  (du -sxh "$out" | cut -f1 > "$du1") &
  (du -sxh "$target/" | cut -f1 > "$du2") &
  wait
  du_out="$(cat "$du1" 2>/dev/null || true)"
  du_target="$(cat "$du2" 2>/dev/null || true)"
  rm -f -- "$du1" "$du2"
  echo "cargo delta: packed $(wc -l < "$files") files, $du_out (target $du_target)"
  rm -f -- "$files"
}

"$command"
