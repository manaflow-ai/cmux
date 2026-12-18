#!/usr/bin/env bash
# Warm, incremental cross-channel universal Release compile for release.yml build-universal.
#
# Reuses a persistent host DerivedData slot (falling back to the workspace when ephemeral or busy),
# APFS-clones the freshest warm Build/ across release, RC, nightly-next, and DEV channels on cold start,
# seeds SwiftPM binary artifacts from the host golden store, skips index-store emission for Release,
# and uses content-hash incrementality (XCBUILD_FILE_SYSTEM_MODE=checksum-only +
# -enable-incremental-file-hashing) so unchanged Swift modules are not rebuilt across checkouts.
set -euo pipefail

archs="${NIGHTLY_COMPILE_ARCHS:-arm64 x86_64}"
derived_data="$PWD/build-universal"
persistent_slot=""
slot_root=""
warm_incremental=0
warm_universal_ready=0

resolve_slot_root() {
  if [[ -n "${CMUX_DERIVED_DATA_SLOT:-}" && ! -L "${CMUX_DERIVED_DATA_SLOT}" ]]; then
    printf '%s\n' "${CMUX_DERIVED_DATA_SLOT%/}"
    return 0
  fi
  if [[ -n "${CMUX_RELEASE_UNIVERSAL_WARM_ROOT:-}" && ! -L "${CMUX_RELEASE_UNIVERSAL_WARM_ROOT}" ]]; then
    printf '%s\n' "${CMUX_RELEASE_UNIVERSAL_WARM_ROOT%/}"
    return 0
  fi
  local host_xcode_root="${CMUX_HOST_XCODE_ROOT:-/Users/Shared/cmux-build-fleet/xcode}"
  if [[ -d "$host_xcode_root" && -w "$host_xcode_root" ]]; then
    printf '%s\n' "$host_xcode_root"
    return 0
  fi
  return 1
}

pick_freshest_seed_build() {
  local target_build="$1"
  local candidates=()
  if [[ -n "${CMUX_WARM_SEED_CANDIDATES:-}" ]]; then
    local IFS=':'
    # shellcheck disable=SC2206
    candidates=(${CMUX_WARM_SEED_CANDIDATES})
  else
    local host_xcode_root="${CMUX_HOST_XCODE_ROOT:-/Users/Shared/cmux-build-fleet/xcode}"
    candidates=(
      "$slot_root/Build"
      "$host_xcode_root/rc/DerivedData/Build"
      "$host_xcode_root/nightly-next/DerivedData/Build"
      "$HOME/Library/Caches/cmux-nightly-next/one-job/host/DerivedData/Build"
      "$host_xcode_root/dev/DerivedData/Build"
    )
    local rel_cand
    for rel_cand in "$slot_root"/release-*/Build; do
      candidates+=("$rel_cand")
    done
  fi

  local best="" best_mtime=-1 cand mtime
  for cand in "${candidates[@]}"; do
    [[ -n "$cand" && -d "$cand" && "$cand" != "$target_build" ]] || continue
    [[ -d "$cand/Intermediates.noindex" || -d "$cand/Products" ]] || continue
    mtime="$(python3 -c 'import os, sys
p = sys.argv[1]
best = int(os.stat(p).st_mtime)
for sub in ("Products", "Intermediates.noindex"):
    sp = os.path.join(p, sub)
    if os.path.isdir(sp):
        st = int(os.stat(sp).st_mtime)
        if st > best:
            best = st
print(best)' "$cand" 2>/dev/null || echo 0)"
    if [[ "$mtime" =~ ^[0-9]+$ ]] && (( mtime > best_mtime )); then
      best="$cand"
      best_mtime="$mtime"
    fi
  done
  [[ -n "$best" ]] && printf '%s\n' "$best"
}

seed_derived_data_build() {
  local slot_dd="$1"
  local apfs_clone="$PWD/scripts/ci/apfs_clone.py"
  [[ ! -d "$slot_dd/Build" && -f "$apfs_clone" ]] || return 0
  local seed_build
  seed_build="$(pick_freshest_seed_build "$slot_dd/Build" || true)"
  [[ -n "$seed_build" ]] || return 0
  local staging="$slot_dd/Build.seed.$$"
  rm -rf "$staging"
  if python3 "$apfs_clone" "$seed_build" "$staging" 2>/dev/null; then
    rm -rf "$staging/Intermediates.noindex/XCBuildData"
    find "$staging/Products" -maxdepth 2 -name '*.app' -exec rm -rf {} + 2>/dev/null || true
    if mv "$staging" "$slot_dd/Build"; then
      echo "release-universal: APFS-seeded DerivedData from warm channel ($seed_build)" >&2
    else
      rm -rf "$staging"
    fi
  else
    rm -rf "$staging"
  fi
}

setup_persistent_derived_data() {
  slot_root="$(resolve_slot_root || true)"
  [[ -n "$slot_root" ]] || return 0
  local slot_dd="$slot_root/release-universal"
  if ! mkdir -p "$slot_dd" "$slot_root/CompilationCache" 2>/dev/null; then
    return 0
  fi
  if [[ -f "$PWD/scripts/cmux-next/host_build_lock.py" ]]; then
    local lock_status=0
    if exec 9>>"$slot_dd/lock" 2>/dev/null; then
      python3 -I "$PWD/scripts/cmux-next/host_build_lock.py" acquire "$slot_dd/lock" --fd 9 || lock_status=$?
      if (( lock_status != 0 )); then
        exec 9>&-
        echo "::notice title=release universal warm slot::$slot_dd is busy (status $lock_status); building in workspace DerivedData" >&2
        return 0
      fi
    else
      return 0
    fi
  fi

  seed_derived_data_build "$slot_dd"
  if [[ -d "$slot_dd/Build" ]]; then
    warm_incremental=1
  fi
  if [[ -f "$slot_dd/.cmux-universal-built" && -d "$slot_dd/Build" ]]; then
    warm_universal_ready=1
  fi
  find "$slot_dd/Build/Products" -maxdepth 2 -name '*.app' -exec rm -rf {} + 2>/dev/null || true
  rm -rf "$derived_data"
  ln -s "$slot_dd" "$derived_data"
  rm -rf "$slot_dd/CompilationCache.noindex"
  ln -s "$slot_root/CompilationCache" "$slot_dd/CompilationCache.noindex"
  derived_data="$slot_dd"
  persistent_slot="$slot_dd"
  echo "release-universal: using persistent DerivedData $derived_data (warm_incremental=$warm_incremental, warm_universal_ready=$warm_universal_ready)" >&2
}

setup_persistent_derived_data

# Seed SwiftPM binary artifacts (Sentry, WebRTC, GhosttyNextKit, Sparkle, CCmuxAppFFI) from the host
# checksum-keyed store via hard links so xcodebuild never re-downloads them from GitHub on cache miss.
package_cache_args=()
if [[ -f "$PWD/scripts/ci/lib/swiftpm-seed.sh" ]]; then
  # shellcheck source=scripts/ci/lib/swiftpm-seed.sh
  source "$PWD/scripts/ci/lib/swiftpm-seed.sh"
  swiftpm_seed_package_cache "$PWD" "$PWD/.spm-cache/.package-cache" >&2
  package_cache_args=(-packageCachePath "$PWD/.spm-cache/.package-cache")
fi

# Keep cross-checkout incremental builds valid: fresh git checkouts assign new mtimes to unchanged files.
extra_swift_flags=""
if [[ "$warm_incremental" == 1 || -n "$persistent_slot" ]]; then
  export XCBUILD_FILE_SYSTEM_MODE=checksum-only
  extra_swift_flags="-enable-incremental-file-hashing"
fi

cache_settings=()
if [[ -f "$PWD/scripts/ci/fleet-compilation-cache.sh" ]]; then
  while IFS= read -r setting; do
    [[ -n "$setting" ]] && cache_settings+=("$setting")
  done < <(CMUX_FLEET_CAS_REPO_ROOT="$PWD" CMUX_FLEET_CAS_DERIVED_DATA="$derived_data" bash "$PWD/scripts/ci/fleet-compilation-cache.sh" || true)
fi

cas_limit_bytes=3221225472
cas_dir="${slot_root:-/Users/Shared}"
while [[ ! -d "$cas_dir" && "$cas_dir" == /?* ]]; do cas_dir="${cas_dir%/*}"; done
cas_free_kib="$(df -Pk "${cas_dir:-/}" 2>/dev/null | awk 'NR==2 {print $4}')" || cas_free_kib=""
if [[ "$cas_free_kib" =~ ^[0-9]+$ ]] && (( cas_free_kib >= 60 * 1024 * 1024 )); then
  cas_limit_bytes=10737418240
fi

run_build() {
  local caching="$1"
  shift
  local swift_flags_args=()
  if [[ -n "$extra_swift_flags" ]]; then
    # shellcheck disable=SC2016 # $(inherited) is an Xcode build setting, not a shell expansion
    swift_flags_args=("OTHER_SWIFT_FLAGS=\$(inherited) $extra_swift_flags")
  fi
  local cmd=(
    env CMUX_NEXT_TUI_MODE=deferred CMUX_SKIP_ZIG_BUILD=1
    xcodebuild
    -skipPackagePluginValidation -scheme cmux -configuration Release
    -derivedDataPath "$derived_data"
    -destination 'generic/platform=macOS'
    -clonedSourcePackagesDirPath .spm-cache
    ${package_cache_args[@]+"${package_cache_args[@]}"}
    -showBuildTimingSummary
    ARCHS="$archs"
    ONLY_ACTIVE_ARCH=NO
    COMPILER_INDEX_STORE_ENABLE=NO
    COMPILATION_CACHE_ENABLE_CACHING="$caching"
    COMPILATION_CACHE_LIMIT_SIZE="$cas_limit_bytes"
    CODE_SIGNING_ALLOWED=NO
    ${swift_flags_args[@]+"${swift_flags_args[@]}"}
    "$@"
    build
  )
  if [[ -f "$PWD/scripts/ci/run-with-helper-prebuild.py" && "${CMUX_SKIP_HELPER_PREBUILD:-0}" != 1 ]]; then
    python3 "$PWD/scripts/ci/run-with-helper-prebuild.py" \
      --derived-data "$derived_data" --configuration Release --archs "$archs" \
      --log "${RUNNER_TEMP:-/tmp}/helper-prebuild.log" -- \
      "${cmd[@]}"
  else
    "${cmd[@]}"
  fi
}

# Once this persistent DerivedData holds a complete universal (arm64 + x86_64) SwiftDriver record,
# build directly with compilation caching off so SwiftDriver skips unchanged files instead of replaying
# every job from the CAS (matching app-host-build-root.sh). First/cold or single-arch-seeded builds
# use the compilation cache to accelerate missing slices, then stamp .cmux-universal-built on success.
initial_caching=YES
if [[ "$warm_universal_ready" == 1 && "${CMUX_RELEASE_FORCE_COMPILATION_CACHE:-0}" != 1 ]]; then
  initial_caching=NO
fi

if [[ "$initial_caching" == YES ]]; then
  if ! run_build YES ${cache_settings[@]+"${cache_settings[@]}"}; then
    echo "::warning title=Release build cache retry::cached Release build failed; retrying once with compilation caching disabled"
    run_build NO
  fi
else
  run_build NO
fi

if [[ -n "$persistent_slot" ]]; then
  : > "$persistent_slot/.cmux-universal-built"
fi
