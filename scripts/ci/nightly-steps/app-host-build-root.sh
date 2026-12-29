# shellcheck shell=bash
# Sourced by app-build-release.sh: take the nightly Mac's one build root, or keep the slot's own.
#
# Xcode's compilation cache keys hold the absolute source, DerivedData and package checkout paths.
# Each runner slot built in its own workspace into its own kept DerivedData, so one module had a
# different key on every slot, the slots pushed each other's entries out of the size-capped CAS, and
# each slot's incremental build compared against its own last build several tips back
# (nightly_build_state.py). Here every dedicated slot builds from the same tree instead:
#
# - HOST_ROOT/src is this checkout (canonical-build-root.sh: synced in place when the workspace is on
#   another volume, else the old tree goes first and an APFS clone with an rsync fallback replaces it;
#   .git and the products earlier steps put in the checkout come along), HOST_ROOT/DerivedData the
#   kept DerivedData, HOST_ROOT/SourcePackages the packages.
#   The root is the same path on every nightly Mac.
# - flock(2) on HOST_ROOT/lock through fd 9 (scripts/cmux-next/host_build_lock.py), never waited for. xcodebuild and
#   every other child inherit fd 9, so the kernel holds the lock until the last of them exits,
#   however the step ends, and no lock outlives them.
# - A held lock, a lock error or a failed setup builds on the slot's own state (the earlier
#   "Start Release DerivedData empty" step prepared it) at once.
#
# Sets build_root and derived_data (the build reads them) and host_root ('' when not taken).
# CMUX_NIGHTLY_HOST_ROOT names another root; CMUX_NIGHTLY_HOST_BUILD_ROOT=0 switches this off.
# shellcheck disable=SC2034 # read by app-build-release.sh
host_root=""
build_root="$PWD"
derived_data=build-universal
# Every slot's checkout gives a file its own modification time, and the host root takes whichever slot builds, so
# swift-driver, whose incremental build compares times only, saw every Swift file as edited.
# XCBUILD_FILE_SYSTEM_MODE=checksum-only covers Xcode's task graph, not the driver's choice of files: each module
# compiled all of its files on a kept DerivedData (runs 49876653763 and 49880672575, 2026-12-16: 10,946 SwiftCompile
# tasks, 8,524 compilation cache misses, xcodebuild 504-536 s). -enable-incremental-file-hashing makes the driver
# compare the contents of a file whose time changed with the hash in its build record, so only edited files and the
# files that depend on them compile. The flag joins the build's one OTHER_SWIFT_FLAGS (a second one on the command
# line would replace the first).
#
# The compilation cache is off in the host root (host_root_compilation_cache, read by app-build-release.sh). The
# driver records a job Xcode replayed from the cache as never run, so the next build schedules that file again
# ("Scheduling noncascading build", -driver-show-incremental, cmux-infra#9700), replays it again, and so on: every
# build compiled every file, 10,934-10,948 SwiftCompile tasks (2026-12-16). The files the cache missed and the
# compiler really built were the only ones the next build skipped: the 1,264 CmuxNextApp files of job 153859333847
# were all misses, and job 153873915068 on the same root skipped all 1,264 and rebuilt the 17 CMUXAuthCore files that
# 153859333847 had replayed. Without the cache, the kept DerivedData and the driver's own record decide, and a build
# compiles only what changed and what depends on it. The fallback DerivedData (no kept root) keeps the cache.
nightly_host_root_swift_file_hashing() {
  local flag=-enable-incremental-file-hashing i
  declare -p notary_test_flags >/dev/null 2>&1 && (( ${#notary_test_flags[@]} > 0 )) || return 0
  for i in "${!notary_test_flags[@]}"; do
    if [[ "${notary_test_flags[i]}" == OTHER_SWIFT_FLAGS=* ]]; then
      [[ " ${notary_test_flags[i]} " == *" $flag "* ]] || notary_test_flags[i]+=" $flag"
      return 0
    fi
  done
  # shellcheck disable=SC2016 # $(inherited) is an Xcode build setting, not a shell expansion
  notary_test_flags=("OTHER_SWIFT_FLAGS=\$(inherited) $flag" "${notary_test_flags[@]}")
}
# Fixed reasons only. The earlier slot prepare does not identify the host tree used for Release.
host_fallback=not_enabled
nightly_host_root_take() {
  local default_root="/Users/Shared/cmux-build-fleet/xcode/nightly-next"
  [[ "${BUILD_TRACK:-}" == rc ]] && default_root="/Users/Shared/cmux-build-fleet/xcode/rc"
  local workspace="$PWD" root="${CMUX_NIGHTLY_HOST_ROOT:-$default_root}"
  local status=0 head
  # A cold measurement run (DECIDE_COLD_CACHE_DISABLE) builds on nothing kept.
  [[ ("${BUILD_TRACK:-}" == nightly-next || "${BUILD_TRACK:-}" == rc) && "${CMUX_NIGHTLY_HOST_BUILD_ROOT:-}" == 1 && -z "${DECIDE_COLD_CACHE_DISABLE:-}" ]] || return 0
  if ! { mkdir -p "$root" && exec 9>>"$root/lock"; }; then
    host_fallback=lock_open_failed
    echo "::notice title=nightly host build root::cannot open $root/lock; building in this slot's own tree"
    return 0
  fi
  python3 -I scripts/cmux-next/host_build_lock.py acquire "$root/lock" --fd 9 || status=$?
  if (( status != 0 )); then
    exec 9>&-
    host_fallback=lock_error
    if (( status == 1 )); then host_fallback=lock_busy; fi
    echo "::notice title=nightly host build root::$root is busy or unusable (status $status); building in this slot's own tree"
    return 0
  fi
  head="$(git rev-parse HEAD)"
  # The host's last built commit may be another slot's; bring its objects here so the clean rules
  # can name what changed since it (nightly_build_state.py change_note). A failed fetch changes only that note.
  if git -C "$root/src" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    git -c core.hooksPath=/dev/null fetch --no-recurse-submodules -q --no-tags "$root/src" "+HEAD:refs/nightly-host/last-built" 2>/dev/null || true
  fi
  # The kept tree is synced in place (canonical-build-root.sh); .spm-cache (linked to HOST_ROOT/SourcePackages) and
  # build-universal (removed) are prepare-host's, so the sync leaves them. A clone of the checkout gave every file the
  # checkout's new time each build: Xcode recompiled every C target and rebuilt its pcm (CCmuxScreenKit,
  # CCmuxScreenshots, CmuxNextMallocZone, CmuxNextRemoteLayer, jobs 153917758934 and 153921076378, 2026-12-17), and
  # swift-driver's explicit-module planning found each dependency module older than its inputs ("will be re-built",
  # 3,012 remarks in job 153873915068) and planned again: SwiftDriver tasks summed 1,170-1,346 s on an incremental
  # build against 404 s on a full one. A file whose bytes match keeps its time; a changed one gets the current time.
  # Exclude background build output trees (cmux-tui/target is actively written by the parallel cmux-tui-client
  # cargo build, and webviews/node_modules is unused after web bundles are installed into Resources). Walking
  # cmux-tui/target cost 72.5 s and crashed sync_tree on a disappearing .rcgu.o file (nightly run 50228347142),
  # falling back to a 107 s whole-tree copy that wiped out --keep-identical-times across all 158 Swift modules.
  if env -u GITHUB_ENV CMUX_CI_CANONICAL_ROOT="$root" CMUX_CI_CANONICAL_KEEP=".spm-cache build-universal" \
    CMUX_CI_CANONICAL_EXCLUDE="cmux-tui/target webviews/node_modules" \
    CMUX_CI_CANONICAL_SYNC=1 CMUX_CI_CANONICAL_KEEP_IDENTICAL_TIMES=1 \
    scripts/ci/canonical-build-root.sh "$workspace" >&2 \
    && [[ "$(git -C "$root/src" rev-parse HEAD 2>/dev/null)" == "$head" ]] \
    && python3 scripts/ci/nightly_build_state.py prepare-host "$root"; then
    # shellcheck disable=SC2034 # read by app-build-release.sh
    host_root="$root"
    build_root="$root/src"
    derived_data="$root/DerivedData"
    # Each slot's checkout has its own file times: compare contents (release-compile-fleet-cas.sh).
    export XCBUILD_FILE_SYSTEM_MODE=checksum-only
    nightly_host_root_swift_file_hashing
    # shellcheck disable=SC2034 # read by app-build-release.sh
    host_root_compilation_cache=NO
    if [[ "${CMUX_NEXT_ACPMUX_BIN:-}" == "$workspace/"* ]]; then
      export CMUX_NEXT_ACPMUX_BIN="$build_root/${CMUX_NEXT_ACPMUX_BIN#"$workspace/"}"
    fi
    # A relative cache root stays the workspace's, which the cache save step reads.
    if [[ -n "${CMUX_NEXT_OPTCHAT_CHIEF_CACHE:-}" && "$CMUX_NEXT_OPTCHAT_CHIEF_CACHE" != /* ]]; then
      export CMUX_NEXT_OPTCHAT_CHIEF_CACHE="$workspace/$CMUX_NEXT_OPTCHAT_CHIEF_CACHE"
    fi
    echo "nightly host build root: building $head in $build_root into $derived_data"
  else
    exec 9>&-
    host_fallback=setup_failed
    echo "::warning title=nightly host build root::setting up $root failed; building in this slot's own tree"
  fi
}
nightly_host_root_take
if [[ -z "$host_root" && "${GITHUB_ACTIONS:-}" == true ]]; then
  if [[ -n "${DECIDE_COLD_CACHE_DISABLE:-}" ]]; then host_fallback=cold_requested; fi
  echo "::notice title=Nightly Release state::v=1 mode=fallback reason=$host_fallback tree=slot cas_pruned=unknown cpu_idle_pct=unknown ram_unused_gb=unknown swap_used_gb=unknown disk_free_gb=unknown cpus=unknown" || true
fi
