#!/usr/bin/env bash
# Compile the cmux NEXT DEV Release app and zip it to ARCHIVE (cmux-next.yml,
# "Compile the cmux NEXT DEV Release app"; the step's env sets the build).
#
# Its warm state is Xcode's compilation cache (lib/compilation-cache.sh). The
# cache's keys hold the absolute source and DerivedData paths, and a runner's
# own paths (its workspace, its RUNNER_NAME DerivedData) made one cache per
# runner instance. The DEV compile lands on 30+ of them (cmuxNN-glaeda-K), so
# every compile was cold. On a mini with the cache on, this builds from ONE
# tree per host instead, HOST_ROOT/src, into one DerivedData per host
# (release-derived-data-path.sh --host), so the keys match whichever instance
# builds:
#
# - The tree is this checkout, cloned whole by canonical-build-root.sh, as the
#   owned catch-up and compile admission build at a fixed root: the old tree is
#   removed first (no file from an earlier build survives), the copy is an APFS
#   clone with an rsync fallback, and it carries .git and the products earlier
#   steps put in the checkout (the cmux-tui tree, the web bundles).
# - Only the CAS and SourcePackages carry over in the DerivedData
#   (check-cmux-scheme-compile.sh starts a cache build from an empty tree
#   around them; kept build products linked stale objects, #21761).
# - Two instances on a host never build there at once: host_build_lock.py
#   takes flock(2) on HOST_ROOT/lock through fd 9, without waiting. Every child
#   (the clone, xcodebuild, ditto) inherits fd 9, so the kernel holds the lock
#   until the last of them exits, however this script ends (SIGKILL included),
#   and no lock outlives them.
#
# A busy lock, a lock error or a failed tree setup builds the old way at once,
# per runner instance from the checkout (release-derived-data-path.sh, still
# with the cache). Nothing waits for another job and no host is reserved.
#
# The Swift compilation mode follows the build mode when
# CMUX_NEXT_SWIFT_COMPILATION_MODE is auto (the workflow's default; a repo
# variable naming wholemodule or singlefile wins). A host build compiles
# singlefile: that is what the host cache holds and replays (509/509 hits,
# about 130 s), and a first build in a new host tree compiles singlefile too:
# it can install the fleet seed (dev_cas_seed.py, keyed by this mode, so it
# runs after the mode is chosen) and it fills the cache the next landing
# replays (a whole-module first build would leave no singlefile entries, and
# the next one would be cold again). Any
# A Blacksmith VM keeps nothing between jobs, so the workflow restores its cache
# from actions/cache (served next to the runner) and sets CMUX_NEXT_DEV_VM_CACHE=1:
# vm mode builds from the checkout into RUNNER_TEMP (the same paths on every VM,
# dev-vm-cas-key.sh) singlefile, like a host build, and the workflow saves the
# cache after it. Any other build (lock busy, setup failed, cache off, a mini-less
# runner without a restored cache) has no cache to
# replay and never fills the host's, so it compiles whole-module: 0/509 hits
# singlefile took about 808 s, whole-module about 545 s.
#
# CMUX_NEXT_DEV_COMPILE_REPORT, when set, gets mode=, swift_mode=, derived_data= and, in host
# mode, previous_sha= (the commit the host tree held before this build, the
# newest build its cache holds) before the compile starts. A host build also
# prints `compilation cache source sha: <sha>` for the per-landing harness.
#
# The fleet-shared compile cache (dev_cas_seed.py): in host mode, before the
# compile, a host whose cache is missing or older than the fleet's newest seed
# installs that seed; after it, the host records the commit its cache holds
# (HOST_ROOT/cas-origin.json) and, with CMUX_NEXT_DEV_CAS_PACK_DIR set, packs the
# cache for the workflow to publish. The store's URL and token
# (CMUX_NEXT_DEV_CAS_URL, CMUX_NEXT_DEV_CAS_TOKEN) and the records' read token
# (CMUX_NEXT_DEV_CAS_GH_TOKEN) reach only that step, never the build's
# environment. Without them nothing is fetched; a miss or any error compiles as
# before.
#
# Usage: compile-dev-release.sh ARCHIVE
set -euo pipefail

archive="${1:?usage: compile-dev-release.sh ARCHIVE}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
workspace="$(cd "$here/../.." && pwd -P)"
host_root="${HOME:?}/Library/Caches/cmux-next-ci/dev-daily-release/host"
lock="$host_root/lock"
cas_seed_token="${CMUX_NEXT_DEV_CAS_TOKEN:-}"
cas_seed_gh_token="${CMUX_NEXT_DEV_CAS_GH_TOKEN:-}"
unset CMUX_NEXT_DEV_CAS_TOKEN CMUX_NEXT_DEV_CAS_GH_TOKEN
# Every caller builds the published DEV app (the DEV daily's compile step, its build-fleet step and the
# per-landing compile whose app the daily reuses), which ships what NIGHTLY ships: dev-product-components.sh
# fetches the pinned Chromium engine and starts the helper builds before the compile, and bundles and checks
# them after it. CMUX_NEXT_DEV_PRODUCT=0 builds the bare compile (tests). The engine's read-only R2
# credentials reach only that fetch, never the build's environment.
dev_product="${CMUX_NEXT_DEV_PRODUCT:-1}"
cef_r2_env=()
for name in CMUX_CEF_R2_ACCOUNT_ID CMUX_CEF_R2_ACCESS_KEY_ID CMUX_CEF_R2_SECRET_ACCESS_KEY; do
  [[ -z "${!name:-}" ]] || cef_r2_env+=("$name=${!name}")
  unset "$name"
done
product_state=""

# Closing this script's fd 9 drops its share of the lock; a child still running
# keeps it until it exits.
release_lock() { exec 9>&-; }
trap 'exit 143' TERM INT HUP
if [[ "$dev_product" == 1 ]]; then
  product_state="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-next-dev-product"
  rm -rf -- "$product_state"
  mkdir -p "$product_state"
  trap '"$here/dev-product-components.sh" stop "$product_state"' EXIT
  (
    if (( ${#cef_r2_env[@]} )); then export "${cef_r2_env[@]}"; fi
    exec "$here/dev-product-components.sh" start "$product_state"
  )
  # The compile's embed phases read the fetched engine and remote browser host from this cache, and
  # fail rather than ship the DEV app without them (embed-cef.sh, embed-remote-browser-host.sh).
  # check-cmux-scheme-compile.sh embeds the engine only when it sees CMUX_NEXT_DEV_PRODUCT=1.
  export CMUX_CEF_CACHE_DIR="$product_state/cef-cache" CMUX_NEXT_REQUIRE_CEF=1 CMUX_NEXT_REQUIRE_RB_HOST=1
  export CMUX_NEXT_DEV_PRODUCT=1
fi
cef_r2_env=()

build_root="$workspace"
derived_data=""
mode=instance
reason=""
previous_sha=""

# The host tree for this commit, or a failure (the caller falls back).
host_setup() {
  local src="$host_root/src" head
  head="$(git -C "$workspace" rev-parse HEAD)" || return 1
  previous_sha="$(git -C "$src" rev-parse HEAD 2>/dev/null || true)"
  env -u GITHUB_ENV CMUX_CI_CANONICAL_ROOT="$host_root" \
    "$workspace/scripts/ci/canonical-build-root.sh" "$workspace" >&2 || return 1
  [[ "$(git -C "$src" rev-parse HEAD 2>/dev/null)" == "$head" ]] || {
    echo "compile-dev-release: $src is not at $head after the clone" >&2
    return 1
  }
  derived_data="$("$here/release-derived-data-path.sh" dev-daily-release Release --host)" || return 1
  build_root="$src"
}

if [[ "${CMUX_NEXT_RUNNER:-}" != glaeda-* && "${CMUX_NEXT_RUNNER:-}" != mac-* && "${CMUX_NEXT_RUNNER:-}" != cmux-mac* && "${CMUX_NEXT_DEV_VM_CACHE:-0}" == 1 && "${CMUX_NEXT_COMPILATION_CACHE:-0}" == 1 ]]; then
  # A Blacksmith VM whose cache the workflow restored from actions/cache (dev-vm-cas-key.sh): it
  # builds from the checkout into RUNNER_TEMP, the same paths on every VM, so the cache replays.
  mode=vm
elif [[ "${CMUX_NEXT_RUNNER:-}" != glaeda-* && "${CMUX_NEXT_RUNNER:-}" != mac-* && "${CMUX_NEXT_RUNNER:-}" != cmux-mac* ]]; then
  reason="not a mini"
elif [[ "${CMUX_NEXT_COMPILATION_CACHE:-0}" != 1 ]]; then
  reason="compilation cache off"
else
  lock_status=0
  { mkdir -p "$host_root" && exec 9>>"$lock" && python3 -I "$here/host_build_lock.py" acquire "$lock" --fd 9; } \
    || lock_status=$?
  (( lock_status == 0 )) || release_lock 2>/dev/null || true
  case "$lock_status" in
    0)
      if host_setup; then
        mode=host
      else
        reason="host tree setup failed"
        derived_data=""
        previous_sha=""
        build_root="$workspace"
        release_lock
      fi
      ;;
    1) reason="another build holds the host root" ;;
    *) reason="host lock error ($lock_status)" ;;
  esac
fi

if [[ "$mode" == host ]]; then
  # The acpmux the bundle phase copies, from this tree when it came from the checkout.
  if [[ "${CMUX_NEXT_ACPMUX_BIN:-}" == "$workspace/"* ]]; then
    export CMUX_NEXT_ACPMUX_BIN="$build_root/${CMUX_NEXT_ACPMUX_BIN#"$workspace/"}"
  fi
else
  derived_data="$("$here/release-derived-data-path.sh" dev-daily-release Release)"
fi
case "${CMUX_NEXT_SWIFT_COMPILATION_MODE:-auto}" in
  auto)
    if [[ "$mode" == host && "$previous_sha" =~ ^[0-9a-f]{40}$ ]]; then
      swift_mode=singlefile swift_why="host cache from $previous_sha"
    elif [[ "$mode" == host ]]; then
      swift_mode=singlefile swift_why="no host cache yet: singlefile, so the fleet seed applies and this build fills the cache"
    elif [[ "$mode" == vm ]]; then
      swift_mode=singlefile swift_why="VM cache from actions/cache: singlefile, so it replays and this build refills it"
    else
      swift_mode=wholemodule swift_why="cache cold: $reason"
    fi
    ;;
  wholemodule|singlefile)
    swift_mode="$CMUX_NEXT_SWIFT_COMPILATION_MODE" swift_why="set by CMUX_NEXT_SWIFT_COMPILATION_MODE"
    ;;
  *)
    echo "compile-dev-release: unsupported CMUX_NEXT_SWIFT_COMPILATION_MODE '$CMUX_NEXT_SWIFT_COMPILATION_MODE'" >&2
    exit 2
    ;;
esac
export CMUX_NEXT_SWIFT_COMPILATION_MODE="$swift_mode"
if [[ -n "${CMUX_NEXT_DEV_COMPILE_REPORT:-}" ]]; then
  { mkdir -p "$(dirname "$CMUX_NEXT_DEV_COMPILE_REPORT")" &&
    printf 'mode=%s\nswift_mode=%s\nderived_data=%s\nprevious_sha=%s\n' "$mode" "$swift_mode" "$derived_data" "$previous_sha" \
      > "$CMUX_NEXT_DEV_COMPILE_REPORT"; } || true
fi
echo "compile-dev-release: $mode build root${reason:+ ($reason)}: $build_root, DerivedData $derived_data"
echo "compile-dev-release: $swift_why -> $swift_mode"
# The per-landing harness (measure_next_build.py) reads this line for the commit gap.
[[ ! "$previous_sha" =~ ^[0-9a-f]{40}$ ]] || echo "compilation cache source sha: $previous_sha"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'build_mode=%s\nswift_mode=%s\nbuild_root=%s\nderived_data=%s\n' "$mode" "$swift_mode" "$build_root" "$derived_data" >> "$GITHUB_OUTPUT" || true
fi
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  echo "DEV Release compile: $mode build root${reason:+ ($reason)}, $swift_mode ($swift_why)" >> "$GITHUB_STEP_SUMMARY" || true
fi

if [[ "$mode" == host && -f "$here/dev_cas_seed.py" ]]; then
  CMUX_NEXT_DEV_CAS_TOKEN="$cas_seed_token" GH_TOKEN="$cas_seed_gh_token" python3 -I "$here/dev_cas_seed.py" restore \
    --derived-data "$derived_data" --build-root "$build_root" --marker "$host_root/cas-origin.json" \
    --scratch "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cmux-next-dev-cas-restore" \
    || echo "::warning::compile-dev-release: the compile cache seed restore failed; compiling without it" >&2
fi
cas_seed_token="" cas_seed_gh_token=""
"$build_root/scripts/cmux-next/check-cmux-scheme-compile.sh" "$derived_data"
app="$(find "$derived_data/Build/Products/Release" -maxdepth 1 -type d -name 'cmux NEXT DEV.app' -print -quit)"
test -d "$app"
if [[ "$dev_product" == 1 ]]; then
  "$here/dev-product-components.sh" bundle "$product_state" "$app"
  "$here/dev-product-components.sh" verify "$app" "$product_state"
fi
if [[ "$dev_product" == 1 || "${CMUX_NEXT_VERIFY_LOAD_COMMANDS:-0}" == 1 ]]; then
  if [[ -x "$build_root/scripts/verify-bundle-load-commands.sh" || "${CMUX_NEXT_VERIFY_LOAD_COMMANDS:-0}" == 1 || -d "$app/Contents/MacOS" ]]; then
    "$build_root/scripts/verify-bundle-load-commands.sh" "$app"
  fi
fi
"$build_root/scripts/cmux-next/check-app-personalities.sh" "$app"
ditto -c -k --keepParent "$app" "$archive"
if [[ "$mode" == host && -f "$here/dev_cas_seed.py" ]]; then
  python3 -I "$here/dev_cas_seed.py" pack --derived-data "$derived_data" --build-root "$build_root" \
    --marker "$host_root/cas-origin.json" ${CMUX_NEXT_DEV_CAS_PACK_DIR:+--out "$CMUX_NEXT_DEV_CAS_PACK_DIR"} \
    || echo "::warning::compile-dev-release: packing the compile cache seed failed" >&2
fi

# The fleet build's REF capture (cmux-next.yml, after this step) reads this build. The host tree
# and DerivedData are another build's as soon as this script's lock goes, so with the capture on
# they are cloned first, while the lock is held: one clonefile(2) each, about a second. A failed
# clone only means no capture.
if [[ "$mode" == host && "${CMUX_NEXT_EMIT_FRONTEND_COMMAND_LINES:-}" == 1 && -n "${RUNNER_TEMP:-}" ]]; then
  snapshot="$RUNNER_TEMP/hybrid-ref-snapshot"
  rm -rf -- "$snapshot" && mkdir -p "$snapshot" \
    && python3 -I "$build_root/scripts/ci/apfs_clone.py" "$build_root" "$snapshot/src" \
    && python3 -I "$build_root/scripts/ci/apfs_clone.py" "$derived_data" "$snapshot/dd" \
    && { [[ -z "${GITHUB_OUTPUT:-}" ]] || printf 'snapshot=%s\n' "$snapshot" >> "$GITHUB_OUTPUT"; } \
    || { echo "::warning::compile-dev-release: no snapshot for the REF capture" >&2; rm -rf -- "$snapshot" || true; }
fi
