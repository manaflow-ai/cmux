#!/usr/bin/env bash
# Run check-release-compile.sh against the fleet's shared compile cache.
#
# usage: release-compile-fleet-cas.sh [FALLBACK_DERIVED_DATA]
#
# The fleet compile cache is glaeda's fleet-cas: Xcode's compilation cache,
# served on every owned mini by a local node (FLEET_CAS_ROOT/fleet-cas.sock)
# whose upstream is the one store on cmux-lawrence's external SSD. Only the
# trusted writer mini fills it: its node signs every entry, the store takes
# writes only from that host and only signed entries, and every reader node is
# read-only and drops an entry whose signature does not verify against the
# trusted key. An entry is keyed by the compile job's full inputs, so it is
# bound to the toolchain and the build flags.
#
# Those keys also hold the absolute source and DerivedData paths, so a hit
# needs the writer and the reader to build from the same paths. Both build from
# one canonical root per host, CMUX_NEXT_RELEASE_CAS_ROOT (default
# FLEET_CAS_ROOT/next-release): ROOT/src is an exact clone of the checkout
# (canonical-build-root.sh) and ROOT/DerivedData the DerivedData. A flock on
# ROOT/lock (host_build_lock.py, never waited for) keeps it to one build at a
# time; the lock goes with the last child holding it.
#
# CMUX_NEXT_RELEASE_FLEET_CAS:
#   off (default)  check-release-compile.sh FALLBACK_DERIVED_DATA, as before.
#   read           CI on an owned mini. With the node answering and the root
#                  free, build in the canonical root. Its DerivedData is kept,
#                  so the build is incremental from the host's last Release
#                  compile there (changes judged by content, not file times),
#                  and every task that has to run asks the cache first. A node
#                  that does not answer builds the same way in a second root,
#                  CMUX_NEXT_RELEASE_PLAIN_ROOT (default FLEET_CAS_ROOT/
#                  next-release-plain), with the cache off; "off" there builds
#                  the fallback way. A busy root or a failed clone builds the
#                  fallback way at once; nothing waits.
#   write          The trusted writer only (cmuxterm-hq build-fleet catch-up
#                  fill, under fleet-cas-writer-build.sh, which publishes the
#                  fill's marker). Refused in GitHub Actions. The DerivedData
#                  is emptied except SourcePackages, so every task runs and
#                  reaches the store. A down node or busy root is an error.
#
# Exit: check-release-compile.sh's status; 2 usage or refused write; 3 (write)
# the node is down; 75 (write) the root is busy or could not be set up.
set -euo pipefail

# FALLBACK_DERIVED_DATA is optional: check-release-compile.sh routes itself here (its own flags in
# CMUX_NEXT_RELEASE_FLAGS, one per line) and a caller that gave it no path has no fallback of its own.
fallback_dd="${1:-}"
flags=()
while IFS= read -r flag; do [[ -z "$flag" ]] || flags+=("$flag"); done <<< "${CMUX_NEXT_RELEASE_FLAGS:-}"
unset CMUX_NEXT_RELEASE_FLAGS
# check-release-compile.sh does not route itself here again (it would loop).
export CMUX_NEXT_RELEASE_CAS_ROUTED=1
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
workspace="$(cd "$here/../.." && pwd -P)"
mode="${CMUX_NEXT_RELEASE_FLEET_CAS:-off}"
fleet_root="${FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}"
cas_root="${CMUX_NEXT_RELEASE_CAS_ROOT:-$fleet_root/next-release}"

case "$mode" in
  off|read|write) ;;
  *) echo "release-compile-fleet-cas: CMUX_NEXT_RELEASE_FLEET_CAS must be off, read or write, not '$mode'" >&2; exit 2 ;;
esac
if [[ "$mode" == write && "${GITHUB_ACTIONS:-}" == true ]]; then
  echo "release-compile-fleet-cas: write is the trusted writer's fill only, never a GitHub Actions job" >&2
  exit 2
fi

note() {
  echo "release-compile-fleet-cas: $*"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || echo "Release compile fleet cache: $*" >> "$GITHUB_STEP_SUMMARY" || true
}

# Build the old way, from this checkout into FALLBACK_DERIVED_DATA, with no fleet cache.
fallback() {
  note "$1; building without it${fallback_dd:+ in $fallback_dd}"
  exec 9>&-
  [[ -z "${GITHUB_ENV:-}" || -z "$fallback_dd" ]] || echo "CMUX_NEXT_RELEASE_DERIVED_DATA=$fallback_dd" >> "$GITHUB_ENV" || true
  unset CMUX_NEXT_RELEASE_XCODE_SETTINGS
  exec "$workspace/scripts/cmux-next/check-release-compile.sh" ${flags[@]+"${flags[@]}"} ${fallback_dd:+"$fallback_dd"}
}
# write fails instead of falling back: a fill that did not use the cache must not publish a marker.
refuse_or_fallback() {  # code reason
  if [[ "$mode" == write ]]; then
    echo "release-compile-fleet-cas: $2; no fill" >&2
    exit "$1"
  fi
  fallback "$2"
}

[[ "$mode" != off ]] || fallback "off (CMUX_NEXT_RELEASE_FLEET_CAS)"

settings_helper="$fleet_root/bin/fleet-cas-settings.sh"
socket="$fleet_root/fleet-cas.sock"
helper_output=""
if [[ -x "$settings_helper" && -S "$socket" ]]; then
  helper_output="$("$settings_helper" "$socket" 2>/dev/null | head -n 8)" || helper_output=""
fi
# Only the plugin and its socket come from the helper (as compile-app-host-test-product.sh takes
# them); the CAS path is the fleet root's fixed one below, whatever the helper prints.
plugin_settings="" plugin_ok=0 remote_ok=0
while IFS= read -r setting; do
  case "$setting" in
    COMPILATION_CACHE_ENABLE_PLUGIN=YES) plugin_ok=1 ;;
    COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*) remote_ok=1 ;;
    *) continue ;;
  esac
  plugin_settings+="$setting"$'\n'
done < <(printf '%s\n' "$helper_output")
plugin_settings="${plugin_settings%$'\n'}"
use_cache=1
if ! (( plugin_ok && remote_ok )); then
  [[ "$mode" != write ]] || refuse_or_fallback 3 "the fleet-cas node does not answer on $socket"
  # No node (every AWS Mac, a mini whose node is down): still build incrementally, in a canonical
  # root of its own with the cache off. The fallback DerivedData is keyed on the runner's name, and
  # a per-job runner's name is new for every job, so it was always cold: 6 of the 16 Release compiles
  # cut at 60 min on per-job runners, 2026-11-24..26. Its own root, because turning the cache on or
  # off in one DerivedData rebuilds everything. CMUX_NEXT_RELEASE_PLAIN_ROOT=off builds the old way.
  plain_root="${CMUX_NEXT_RELEASE_PLAIN_ROOT:-$fleet_root/next-release-plain}"
  [[ "$plain_root" != off ]] || fallback "the fleet-cas node does not answer on $socket"
  note "the fleet-cas node does not answer on $socket; building in the host's plain root, cache off"
  cas_root="$plain_root"
  use_cache=0
fi

# The lock, without waiting: busy means another Release compile owns the root right now.
lock_status=0
{ mkdir -p "$cas_root" && exec 9>>"$cas_root/lock" && python3 -I "$here/host_build_lock.py" acquire "$cas_root/lock" --fd 9; } \
  || lock_status=$?
case "$lock_status" in
  0) ;;
  1) refuse_or_fallback 75 "another build holds $cas_root" ;;
  *) refuse_or_fallback 75 "cannot lock $cas_root (status $lock_status)" ;;
esac

src="$cas_root/src"
derived_data="$cas_root/DerivedData"
head="$(git -C "$workspace" rev-parse HEAD)" || refuse_or_fallback 75 "cannot read this checkout's HEAD"
env -u GITHUB_ENV CMUX_CI_CANONICAL_ROOT="$cas_root" "$workspace/scripts/ci/canonical-build-root.sh" "$workspace" >&2 \
  || refuse_or_fallback 75 "could not clone this checkout into $src"
[[ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" == "$head" ]] \
  || refuse_or_fallback 75 "$src is not at $head after the clone"

if [[ "$mode" == write ]]; then
  # Every task must run so its result reaches the store: start from nothing but the packages.
  mkdir -p "$derived_data"
  for entry in "$derived_data"/* "$derived_data"/.[!.]*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    [[ "${entry##*/}" == SourcePackages ]] || rm -rf -- "$entry"
  done
elif [[ -d "$derived_data" ]]; then
  # The same bound as the per-runner Release DerivedData (release-derived-data-path.sh).
  size_kib="$(du -sk "$derived_data" | cut -f1)"
  if (( size_kib > 12 * 1024 * 1024 )); then
    note "kept DerivedData over 12 GiB; starting it over"
    rm -rf -- "$derived_data"
  fi
fi

if (( use_cache )); then
  cas_limit_bytes=3221225472
  if [[ -f "$here/lib/compilation-cache.sh" ]]; then
    # shellcheck source=lib/compilation-cache.sh
    source "$here/lib/compilation-cache.sh"
    cas_limit_bytes="$(cmux_next_cas_limit_bytes "$fleet_root/cas")"
  fi
  # Match scripts/ci/fleet-compilation-cache.sh: prefix-map checkout and DerivedData to
  # /^repo and /^dd so keys are path-portable across checkouts and reusable across channels,
  # and disable Swift batch mode when caching is enabled (Xcode 27.2 replayCachedDiagnostics guard).
  # Match scripts/ci/fleet-compilation-cache.sh: Xcode 26.6 does not unmap
  # *_OTHER_PREFIX_MAPPINGS in appintentsmetadataprocessor; emit them only on
  # Xcode >= 27 (or when version.plist cannot be read).
  _xcode_major=""
  _dev_dir="${DEVELOPER_DIR:-}"
  [[ -n "$_dev_dir" ]] || _dev_dir="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$_dev_dir" && -f "$_dev_dir/../version.plist" ]]; then
    _xcode_major="$(sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\([0-9][0-9]*\).*/\1/p;}' "$_dev_dir/../version.plist" | head -n 1)"
  fi
  prefix_maps=()
  if [[ -z "$_xcode_major" ]] || (( _xcode_major >= 27 )); then
    for _pair in "${src%/}:/^repo" "${derived_data%/}:/^dd"; do
      _p="${_pair%%:*}" _t="${_pair#*:}"
      case "$_p" in *[[:space:]]*) ;; /?*) prefix_maps+=("$_p=$_t") ;; esac
    done
  fi
  other_prefix_lines=()
  if (( ${#prefix_maps[@]} > 0 )); then
    other_prefix_lines=(
      "SWIFT_OTHER_PREFIX_MAPPINGS=${prefix_maps[*]}"
      "CLANG_OTHER_PREFIX_MAPPINGS=${prefix_maps[*]}"
    )
  fi
  # The local CAS path is part of the keys too, so it is the fleet root's fixed one.
  CMUX_NEXT_RELEASE_XCODE_SETTINGS="$(printf '%s\n' \
    COMPILATION_CACHE_ENABLE_CACHING=YES \
    "COMPILATION_CACHE_LIMIT_SIZE=$cas_limit_bytes" \
    "COMPILATION_CACHE_CAS_PATH=$fleet_root/cas" \
    SWIFT_ENABLE_PREFIX_MAPPING=YES \
    CLANG_ENABLE_PREFIX_MAPPING=YES \
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES \
    CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
    COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES \
    'SWIFT_ENABLE_BATCH_MODE=$(CMUX_CI_SWIFT_BATCH_WHEN_CACHE_$(COMPILATION_CACHE_ENABLE_CACHING))' \
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO \
    CMUX_CI_SWIFT_BATCH_WHEN_CACHE_NO=YES \
    ${other_prefix_lines[@]+"${other_prefix_lines[@]}"} \
    "$plugin_settings")"
  export CMUX_NEXT_RELEASE_XCODE_SETTINGS
else
  unset CMUX_NEXT_RELEASE_XCODE_SETTINGS
fi
# clear-stale-scheme-build-state.sh accepts this root's DerivedData (stale-module recovery).
export CMUX_NEXT_RELEASE_CAS_ROOT="$cas_root"
# Every runner on the host has its own checkout, with its own file times, and the clone keeps
# them: compare contents, so a file that did not change is not rebuilt from the kept DerivedData
# whichever runner cloned it (as compile-app-host-test-product.sh does).
export XCBUILD_FILE_SYSTEM_MODE=checksum-only
[[ -z "${GITHUB_ENV:-}" ]] || echo "CMUX_NEXT_RELEASE_DERIVED_DATA=$derived_data" >> "$GITHUB_ENV" || true
if (( use_cache )); then
  note "$mode: building $head in $src into $derived_data through the fleet-cas node"
else
  note "$mode: building $head in $src into $derived_data (kept, no compile cache)"
fi
# The clone's own script, so the build's paths are the canonical ones.
exec "$src/scripts/cmux-next/check-release-compile.sh" ${flags[@]+"${flags[@]}"} "$derived_data"
