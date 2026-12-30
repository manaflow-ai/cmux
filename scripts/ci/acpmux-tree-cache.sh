#!/usr/bin/env bash
# Restore or save the app bundle's acpmux by its cmux-tui tree key.
#
#   acpmux-tree-cache.sh restore <output>   exit 0: <output> is this tree's acpmux; 1: a miss, build it
#   acpmux-tree-cache.sh save    <output>   uploads <output>; never fails the step
#
# The app compile jobs (cmux-next.yml cmux-scheme-compile, cmux-next-dev-landing.yml dev-landing-compile) bundle this commit's
# acpmux. When their cmux-tui tree is not published yet they run on an older published tree
# (CMUX_TUI_TREE_KEY) whose acpmux is another commit's, so they compiled acpmux with Cargo, about 20 min
# on a Mac, on every run: consecutive feat-cmux-next commits that change no cmux-tui input, and the Debug
# and DEV Release compiles of one commit, each built the same binary again.
#
# The binary is a function of the tree key (pin-cmux-tui.sh key: cmux-tui-tree-inputs.txt names the
# cmux-tui workspace, build-acpmux.sh, the feature and Go scripts and the ghostty-next pointer) plus the
# requested architectures and any CARGO_PROFILE_RELEASE_* overrides, so an entry saved under HEAD's own
# key is reused by later commits of the same tree and by the sibling build, in seconds.
#
# Every Mac in the build fleet also keeps its own copy (CMUX_ACPMUX_TREE_HOST_CACHE, default
# /Users/Shared/cmux-build-fleet/cache/acpmux-tree when that cache folder exists; empty turns it off): no job
# that builds acpmux holds the bucket's save credentials, so the bucket never filled and every DEV Release
# compile built acpmux again (job 147851671144). A save always writes the host copy and seeds fail-open Prism
# CAS + prismd L1 AC (`acpmux_tree_prism_cache.py`); a restore reads the host copy, then Prism CAS, then the
# bucket. The newest HOST_KEEP entries stay.
set -euo pipefail

mode="${1:-}"
output="${2:-}"
if [[ "$mode" != restore && "$mode" != save ]] || [[ -z "$output" ]]; then
  echo "usage: acpmux-tree-cache.sh restore|save <output>" >&2
  exit 2
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
prism_helper="$script_dir/acpmux_tree_prism_cache.py"
cd "$repo_root"

note() { echo "acpmux-tree-cache: $*" >&2; }
sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
clone_file() { cp -c -f "$1" "$2" 2>/dev/null || cp -f "$1" "$2"; }
clone_dir() { cp -c -R "$1" "$2" 2>/dev/null || { rm -rf "$2"; cp -R "$1" "$2"; }; }
prism_enabled() {
  [[ -f "$prism_helper" ]] || return 1
  [[ "${CMUX_ACPMUX_TREE_NO_PRISM_CACHE:-0}" != 1 ]] || return 1
  [[ "${CMUX_PRISMD_DISABLE:-0}" != 1 ]] || return 1
  case "${CMUX_PRISM_DAEMON:-}" in 0|off|OFF|false|FALSE|no|NO) return 1 ;; esac
  return 0
}

# HEAD's own tree, never the fallback one the job runs on.
if ! key="$(env -u CMUX_TUI_TREE_KEY scripts/cmux-next/pin-cmux-tui.sh key --rev HEAD 2>/dev/null)" ||
   [[ ! "$key" =~ ^[0-9a-f]{40}$ ]]; then
  note "no tree key for HEAD; ${mode} skipped"
  [[ "$mode" == restore ]] && exit 1 || exit 0
fi
# The same architecture and profile naming build-acpmux.sh uses for its own cache.
archs=""
for arch in ${CMUX_NEXT_ACPMUX_ARCHS:-$(uname -m)}; do
  case "$arch" in
    arm64|aarch64|aarch64-apple-darwin) arch=arm64 ;;
    x86_64|x86_64-apple-darwin|amd64) arch=x86_64 ;;
    *) note "unsupported architecture '$arch'; ${mode} skipped"; [[ "$mode" == restore ]] && exit 1 || exit 0 ;;
  esac
  [[ " $archs " == *" $arch "* ]] || archs="${archs:+$archs }$arch"
done
profile_spec=""
for profile_var in $(compgen -v CARGO_PROFILE_RELEASE_ | LC_ALL=C sort); do
  profile_spec+="${profile_var#CARGO_PROFILE_RELEASE_}=${!profile_var};"
done
profile_suffix=""
[[ -z "$profile_spec" ]] || profile_suffix="-profile-$(printf '%s' "$profile_spec" | shasum -a 256 | cut -c1-12)"
name="acpmux-v1-$key-${archs// /-}$profile_suffix"

work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/acpmux-tree-cache.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ -z "${CMUX_ACPMUX_TREE_HOST_CACHE+x}" && -d /Users/Shared/cmux-build-fleet/cache ]]; then
  CMUX_ACPMUX_TREE_HOST_CACHE=/Users/Shared/cmux-build-fleet/cache/acpmux-tree
fi
host_cache="${CMUX_ACPMUX_TREE_HOST_CACHE:-}"
host_keep=6

prism_host_args=()
[[ -z "$host_cache" ]] || prism_host_args=(--host-cache "$host_cache")

if [[ "$mode" == save ]]; then
  [[ -x "$output" && -f "$output" && ! -L "$output" ]] || { note "no executable at $output; nothing saved"; exit 0; }
  mkdir -p "$work/entry"
  clone_file "$output" "$work/entry/acpmux"
  sha256_of "$work/entry/acpmux" > "$work/entry/acpmux.sha256"
  printf '%s\n' "$key" > "$work/entry/tree-key"
  if [[ -n "$host_cache" ]] && mkdir -p "$host_cache" 2>/dev/null; then
    # Staged beside the entry and renamed into place, so a restore never reads half an entry.
    staged="$host_cache/.$name.$$"
    if rm -rf "$staged" && clone_dir "$work/entry" "$staged" && rm -rf "$host_cache/$name" && mv "$staged" "$host_cache/$name"; then
      note "kept $name on this host ($host_cache)"
      # shellcheck disable=SC2012
      ls -1t "$host_cache" 2>/dev/null | grep '^acpmux-v1-' | tail -n "+$((host_keep + 1))" |
        while IFS= read -r old; do rm -rf "${host_cache:?}/$old"; done || true
    else
      rm -rf "$staged"
      note "host copy of $name failed; ignored"
    fi
  fi
  if prism_enabled; then
    python3 -I "$prism_helper" store --name "$name" --src "$work/entry" "${prism_host_args[@]+"${prism_host_args[@]}"}" || true
  fi
  GITHUB_OUTPUT="" bash scripts/ci/r2-cache.sh save "$work/entry" "$name" >&2 || note "save of $name failed; ignored"
  exit 0
fi

restored_from=""
if [[ -n "$host_cache" && -f "$host_cache/$name/acpmux" ]] && clone_dir "$host_cache/$name" "$work/entry" 2>/dev/null; then
  note "found $name on this host ($host_cache)"
  restored_from="host"
elif prism_enabled && python3 -I "$prism_helper" restore --name "$name" --dest "$work/entry" "${prism_host_args[@]+"${prism_host_args[@]}"}"; then
  restored_from="prism"
else
  rm -rf "$work/entry"
  GITHUB_OUTPUT="" bash scripts/ci/r2-cache.sh restore "$work/entry" "$name" >&2 || true
  restored_from="r2"
fi
entry="$work/entry"
if [[ ! -f "$entry/acpmux" || -L "$entry/acpmux" ]]; then
  note "miss for tree $key ($archs); building"
  exit 1
fi
want="$(cat "$entry/acpmux.sha256" 2>/dev/null || true)"
if [[ "$(cat "$entry/tree-key" 2>/dev/null || true)" != "$key" || "$(sha256_of "$entry/acpmux")" != "$want" ]]; then
  note "entry $name does not match its record; building"
  exit 1
fi
have="$(lipo -archs "$entry/acpmux" 2>/dev/null || true)"
for arch in $archs; do
  [[ " $have " == *" $arch "* ]] || { note "entry $name has architectures '${have:-unknown}', not $archs; building"; exit 1; }
done
if [[ "$restored_from" == r2 ]] && prism_enabled; then
  python3 -I "$prism_helper" store --name "$name" --src "$entry" "${prism_host_args[@]+"${prism_host_args[@]}"}" || true
fi
mkdir -p "$(dirname "$output")"
if [[ -x "$output" && -f "$output" && ! -L "$output" && "$(sha256_of "$output")" == "$want" ]]; then
  note "early-cutoff: $output already matches sha256 ${want:0:12}; preserved mtime"
else
  clone_file "$entry/acpmux" "$output.tmp.$$"
  chmod 755 "$output.tmp.$$"
  # Rename into place: a rewritten Mach-O keeps a stale code signature.
  mv -f "$output.tmp.$$" "$output"
fi
ref_body="$(printf '%s\n' "commit=$(git rev-parse HEAD)" "source=tree-cache $key" "archs=$have" "sha256=$want")"
if [[ ! -f "$output.ref" || "$(cat "$output.ref" 2>/dev/null || true)" != "$ref_body" ]]; then
  printf '%s\n' "$ref_body" > "$output.ref"
fi
note "restored tree $key's acpmux ($have), no Cargo build"
