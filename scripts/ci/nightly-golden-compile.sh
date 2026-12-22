#!/usr/bin/env bash
# nightly-golden-compile.yml: the NEXT nightly's Release compile of the checked-out commit, nothing else (no web
# bundles, signing, notarization or packaging). It runs the same checks and the same xcodebuild settings as
# nightly-steps/app-build-release.sh on the same Xcode and SDK, so a commit it passes is one the nightly compiles.
#
#   nightly-golden-compile.sh LOG
#
# Env: RUNNER_TEMP. Exit 0 compiled, else xcodebuild's status (the log is the caller's to read).
set -euo pipefail
log="${1:?usage: nightly-golden-compile.sh LOG}"
cd "$(git rev-parse --show-toplevel)"

# Use the runner's core grant as the Cargo and Xcode job limit.
xcode_jobs=()
if [[ "${CMUX_SCHED_GRANT_CORES:-}" =~ ^[1-9][0-9]?$ ]]; then
  export CARGO_BUILD_JOBS="$CMUX_SCHED_GRANT_CORES"
  xcode_jobs=(-jobs "$CMUX_SCHED_GRANT_CORES")
  printf 'golden compile parallelism: %s scheduler cores\n' "$CMUX_SCHED_GRANT_CORES"
fi
# Dispatches never share production's mutable tree or publish a source seed.
files_seed=1
if [[ -n "${GITHUB_REF:-}" && "$GITHUB_REF" != refs/heads/feat-cmux-next ]]; then
  derived="${CMUX_GOLDEN_DERIVED_DATA:-${RUNNER_TEMP:?}/golden-derived-data}"
  files_seed=0
else
  derived="${CMUX_GOLDEN_DERIVED_DATA:-$HOME/Library/Caches/cmux-golden-compile/derived-data}"
fi
if [[ "${CMUX_GOLDEN_SKIP_SEED_PUBLISH:-0}" == 1 ]]; then files_seed=0; fi
mkdir -p "$derived"
derived="$(cd "$derived" && pwd -P)"
source_packages="$derived/SourcePackages"
package_cache="$source_packages/.package-cache"
# SwiftPM sources and binary artifacts keyed by the Package.resolved hash: the first job for a lock files its
# resolved SourcePackages in a host store, every later job clones that (APFS clone, no network) before xcodebuild.
# A network clone then only happens when the lock changes. One greppable line says which path the job took:
# "golden swiftpm: seed ...".
resolved_file=cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
resolved_key="$(shasum -a 256 "$resolved_file" 2>/dev/null | cut -c1-16 || true)"
seed_root="${CMUX_SWIFTPM_SEED_DIR:-}"
if [[ -z "$seed_root" ]]; then
  if [[ -w /Users/Shared/cmux || -w /Users/Shared ]]; then seed_root=/Users/Shared/cmux/swiftpm-seed; else seed_root="$HOME/Library/Caches/cmux-swiftpm-seed"; fi
fi
seed_dir="$seed_root/${resolved_key:-none}"
# The fleet-shared seed comes first: the read-only toolchain store every Mac has (converge in build-fleet/toolchain-manifest files
# <volume>/swiftpm-seed/<key>/SourcePackages), so no host fetches what another already resolved. The per-host
# store below is the fallback and the only one a job writes.
vol_seed="${CMUX_TOOLCHAIN_STORE:-/Users/Shared/cmux-toolchain-store}/swiftpm-seed/${resolved_key:-none}"
read_seed_dir="$seed_dir"
[[ ! -d "$vol_seed/SourcePackages" ]] || read_seed_dir="$vol_seed"
swiftpm_seed_state=none
if [[ -n "$resolved_key" && -d "$read_seed_dir/SourcePackages" && ! -d "$source_packages/checkouts" ]]; then
  mkdir -p "$source_packages"
  if cp -cR "$read_seed_dir/SourcePackages/." "$source_packages/" 2>/dev/null; then
    swiftpm_seed_state=hit
    # A cloned seed may name another build's absolute artifact paths.
    if ! python3 -I scripts/ci/swiftpm_seed_rebase.py "$source_packages"; then
      rm -rf -- "$source_packages"
      swiftpm_seed_state=stale
    fi
  else
    swiftpm_seed_state=copy-failed
    rm -rf -- "$source_packages"
  fi
elif [[ -d "$source_packages/checkouts" ]]; then
  swiftpm_seed_state=kept
else
  swiftpm_seed_state=miss
fi
echo "golden swiftpm: seed $swiftpm_seed_state (key ${resolved_key:-none}, from $read_seed_dir)"
# The app-ffi-op-pin check, as the nightly runs it first: a lagging pin is moved in this tree to the published
# release of HEAD's FFI sources, and the check runs again.
{
  if [[ "${CMUX_SKIP_APP_FFI_OP_PIN:-0}" != 1 && -f scripts/cmux-next/check_app_ffi_ops.py ]]; then
    if ! python3 -I scripts/cmux-next/check_app_ffi_ops.py --check-modified; then
      CMUX_SWIFTPM_ARTIFACT_CACHE="$package_cache/artifacts" bash scripts/cmux-next/nightly-app-ffi-tip-pin.sh
      python3 -I scripts/cmux-next/check_app_ffi_ops.py --check-modified
    fi
  fi
  python3 -I scripts/ci/swiftpm_prefetch_binary_artifacts.py \
    --prepare-app-ffi Packages/macOS/CmuxNext "$source_packages"
} 2>&1 | tee "$log"
[[ "${PIPESTATUS[0]}" -eq 0 ]] || exit 1
# SwiftPM's artifact cache is keyed by URL, not checksum. A tip pin that built CCmuxAppFFI from source put that zip
# under the release URL; once the release was published with other bytes, every resolve on that host read the stale
# zip and stopped: "checksum of downloaded artifact of binary target 'CCmuxAppFFI' (345655...) does not match
# checksum specified by the manifest (616d93...)". No golden compile passed for a day, so the NIGHTLY NEXT tick
# promoted nothing (golden jobs 147262632372 and 147265664867, 2026-12-07). The nightly's own build seeds its cache
# the same way (nightly-steps/app-build-release.sh). Seeding links each artifact of the pinned graph from the
# host's checksum-keyed store, downloading what the store lacks, and replaces any cache entry whose bytes are not
# the pinned checksum. It never fails the step: the resolve fetches whatever it missed.
# It seeds -packageCachePath's own artifacts/: seeding the default cache, as this did before, left xcodebuild to
# download every binary target on a seed miss (run 48471380662, scripts/ci/lib/swiftpm-seed.sh).
if [[ "${CMUX_GOLDEN_SKIP_SPM_SEED:-0}" != 1 ]]; then
  # shellcheck source=scripts/ci/lib/swiftpm-seed.sh
  source scripts/ci/lib/swiftpm-seed.sh
  swiftpm_seed_package_cache "$PWD" "$package_cache" 2>&1 | tee -a "$log" || true
fi
# The nightly's Swift defines and its size-optimization settings (the same two libraries).
# shellcheck source=scripts/cmux-next/lib/nightly-swift-defines.sh
source scripts/cmux-next/lib/nightly-swift-defines.sh
# shellcheck source=scripts/cmux-next/lib/swift-size-opt.sh
source scripts/cmux-next/lib/swift-size-opt.sh
size_opt_args=()
while IFS= read -r setting; do size_opt_args+=("$setting"); done < <(swift_size_opt_xcodebuild_args)
# The managed fleet compilation cache, as the nightly's first build uses it; a host without it builds uncached.
# fleet-compilation-cache.sh maps this DerivedData to /^dd in the cache keys, so it must be exported before the
# script runs: a DerivedData outside the checkout otherwise keeps its absolute path in every key and never hits.
export CMUX_FLEET_CAS_DERIVED_DATA="$derived"
cache_settings=()
while IFS= read -r setting; do cache_settings+=("$setting"); done < <(bash scripts/ci/fleet-compilation-cache.sh 2>/dev/null || true)
# Say why the fleet cache is off instead of hiding it: a host without the fleet CAS node compiles on a cold
# host-local cache (12% hits on run 48223549545, which ran on a host with no fleet-cas.sock).
fleet_cas_root="${CMUX_FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}"
if [[ -S "$fleet_cas_root/fleet-cas.sock" && -x "$fleet_cas_root/bin/fleet-cas-settings.sh" ]]; then
  echo "golden compile fleet cache: on ($fleet_cas_root)"
else
  echo "golden compile fleet cache: OFF on $(hostname -s): no fleet-cas.sock or bin/fleet-cas-settings.sh under $fleet_cas_root; compiles use a cold host-local cache"
fi
# fleet-compilation-cache.sh names the cache store and plugin but does not turn caching on; the nightly's
# Release build passes COMPILATION_CACHE_ENABLE_CACHING=YES itself (nightly-steps/app-build-release.sh).
# Without it every golden compile ran with no compile cache (no "cacheable tasks" line in any golden log,
# about 13,000 Swift compiles each), so it was cold on every host. With it, modules a commit does not touch
# come from the shared cache, whichever Mac runs the job. A build-service crash retries once with caching
# off (run-xcodebuild-with-diagnostics.sh).
if ((${#cache_settings[@]})) && [[ "${CMUX_CI_DISABLE_COMPILATION_CACHE:-}" != 1 ]]; then
  cache_settings+=(COMPILATION_CACHE_ENABLE_CACHING=YES)
fi
# Compile only: the Rust helper phases and the zig build are the nightly's own steps (deferred, as there). No web
# bundles are built here, so the "Verify web bundles" phase is told so (CMUX_WEB_BUNDLES_OPTIONAL=1, the project's
# knob for compile-only builds); without it run 47474858747 compiled for 51 min, then failed on that phase alone.
# shellcheck source=scripts/ci/lib/compile-output-cache.sh
source scripts/ci/lib/compile-output-cache.sh
set +e
cmux_compile_cache_run root-golden "$PWD" "$derived/Build/Products/Release" cmux.app -- \
env CMUX_NEXT_TUI_MODE=deferred CMUX_SKIP_ZIG_BUILD=1 CMUX_WEB_BUNDLES_OPTIONAL=1 \
  ./scripts/ci/run-xcodebuild-with-diagnostics.sh -- \
  xcodebuild -skipPackagePluginValidation -scheme cmux -configuration Release -derivedDataPath "$derived" \
    -destination 'generic/platform=macOS' \
    ${xcode_jobs[@]+"${xcode_jobs[@]}"} \
    -clonedSourcePackagesDirPath "$source_packages" -packageCachePath "$package_cache" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO \
    "OTHER_SWIFT_FLAGS=\$(inherited) $CMUX_NIGHTLY_NEXT_SWIFT_DEFINES" \
    ${cache_settings[@]+"${cache_settings[@]}"} \
    ${size_opt_args[@]+"${size_opt_args[@]}"} \
    build 2>&1 | tee -a "$log"
status=${PIPESTATUS[0]}
set -e
# One greppable line for the warm/cold trend: how much of this compile came from the cache.
hits_line="$(grep -oE '[0-9]+ *(hits? *)?/ *[0-9]+ +cacheable tasks?' "$log" 2>/dev/null | tail -n 1 || true)"
echo "golden compile cache: ${hits_line:-no cacheable-tasks line (compile cache off)}" | tee -a "$log"
# The check: a job that started from the seeded tree must not fetch a pinned package from the network.
if [[ "$swiftpm_seed_state" == hit && "${CMUX_GOLDEN_ALLOW_PACKAGE_FETCH:-0}" != 1 ]] \
  && grep -qE '^(Fetching from https://|Cloning source package|Cloning into )' "$log" 2>/dev/null; then
  echo "golden swiftpm: FAIL: seeded from $read_seed_dir but the build still fetched packages from the network:" | tee -a "$log"
  grep -E '^(Fetching from https://|Cloning source package|Cloning into )' "$log" | head -n 5 | tee -a "$log"
  [[ "$status" != 0 ]] || status=1
fi
# A green build with a resolved tree and no store entry files it for the next job (atomic rename; best effort).
if [[ "$status" == 0 && "$files_seed" == 1 && -n "$resolved_key" && ! -d "$seed_dir/SourcePackages" && ! -d "$vol_seed/SourcePackages" && -d "$source_packages/checkouts" ]]; then
  if mkdir -p "$seed_root" 2>/dev/null && tmp_seed="$(mktemp -d "$seed_root/.tmp.XXXXXX" 2>/dev/null)"; then
    mkdir -p "$tmp_seed/SourcePackages"
    if cp -cR "$source_packages/." "$tmp_seed/SourcePackages/" 2>/dev/null && mv "$tmp_seed" "$seed_dir" 2>/dev/null; then
      chmod -R a+rX "$seed_dir" 2>/dev/null || true
      echo "golden swiftpm: filed $seed_dir"
    else
      rm -rf "$tmp_seed"
    fi
  fi
fi
# Capture the required arm64 product while its lease is still held, before any
# optional x86_64 build can replace it. Failure to produce shadow evidence does
# not change the required compile verdict.
if [[ "$status" == 0 && -n "${CMUX_GOLDEN_MANIFEST:-}" ]]; then
  manifest_start=$SECONDS
  if manifest_tmp="$(mktemp "${CMUX_GOLDEN_MANIFEST}.XXXXXX")"; then
    if [[ "${CMUX_GOLDEN_MANIFEST_SHA:-}" =~ ^[0-9a-f]{40}$ ]] &&
        python3 -I scripts/ci/release_product_manifest.py write \
        "$derived/Build/Products/Release/cmux.app" "$manifest_tmp" \
        --sha "${CMUX_GOLDEN_MANIFEST_SHA:?}" --recipe nightly-golden-compile &&
        mv -f "$manifest_tmp" "$CMUX_GOLDEN_MANIFEST"; then
      echo "golden product manifest: captured seconds=$((SECONDS - manifest_start))"
    else
      rm -f "$manifest_tmp"
      echo "::warning::golden product manifest unavailable"
    fi
  else
    echo "::warning::golden product manifest temporary file unavailable"
  fi
fi
# Optional cross-architecture warming must never change the required arm64 log or verdict.
# Only a configured shared compiler cache can benefit the downstream Nightly on another host.
# Keep the arm64 summary, seed validation and seed publication above this pass.
if [[ "$status" == 0 && "${CMUX_GOLDEN_X86_64:-1}" == 1 &&
      " ${cache_settings[*]} " == *" COMPILATION_CACHE_ENABLE_CACHING=YES "* &&
      " ${cache_settings[*]} " == *" COMPILATION_CACHE_ENABLE_PLUGIN=YES "* &&
      " ${cache_settings[*]} " == *" COMPILATION_CACHE_REMOTE_SERVICE_PATH="* ]]; then
  x86_log="$log.x86_64"
  if : > "$x86_log"; then
    x86_start=$SECONDS
    x86_derived="$derived"
    x86_source_packages="$source_packages"
    x86_package_cache="$package_cache"
    x86_cache_settings=("${cache_settings[@]}")
    x86_layout=shared
    # Opt-in measurement arm. Separate build databases, products, module
    # caches and package state while preserving the same pinned source.
    # Do not enable this on the fleet until native parity/cost is measured.
    if [[ "${CMUX_GOLDEN_X86_SPLIT_DERIVED:-0}" == 1 ]]; then
      x86_layout=isolated
      arm_physical="$(cd "$derived" && pwd -P)" || exit "$status"
      x86_derived="$arm_physical.x86_64"
      x86_source_packages="$x86_derived/SourcePackages"
      x86_package_cache="$x86_source_packages/.package-cache"
      # Check the actual shared-cache configuration before preparing another
      # package tree. Both compilers must map this architecture's root.
      x86_cache_settings=()
      if ! x86_settings_output="$(CMUX_FLEET_CAS_DERIVED_DATA="$x86_derived" bash scripts/ci/fleet-compilation-cache.sh 2>/dev/null)"; then
        echo "golden x86_64 warm: skipped (isolated cache settings unavailable)"
        exit "$status"
      fi
      x86_plugin=0
      x86_remote=0
      x86_swift_map=0
      x86_clang_map=0
      while IFS= read -r setting; do
        [[ -n "$setting" ]] || continue
        x86_cache_settings+=("$setting")
        case "$setting" in
          COMPILATION_CACHE_ENABLE_PLUGIN=YES) x86_plugin=1 ;;
          COMPILATION_CACHE_REMOTE_SERVICE_PATH=/*) x86_remote=1 ;;
          SWIFT_OTHER_PREFIX_MAPPINGS=*)
            if [[ " ${setting#*=} " == *" $x86_derived=/^dd "* ]]; then x86_swift_map=1; fi ;;
          CLANG_OTHER_PREFIX_MAPPINGS=*)
            if [[ " ${setting#*=} " == *" $x86_derived=/^dd "* ]]; then x86_clang_map=1; fi ;;
        esac
      done < <(printf '%s\n' "$x86_settings_output")
      if [[ "$x86_plugin$x86_remote$x86_swift_map$x86_clang_map" != 1111 ]]; then
        echo "golden x86_64 warm: skipped (isolated cache mapping unavailable)"
        exit "$status"
      fi
      x86_cache_settings+=(COMPILATION_CACHE_ENABLE_CACHING=YES)
      # Never let the experiment alias the required build or its packages.
      if [[ -L "$x86_derived" || -L "$x86_source_packages" || -L "$x86_package_cache" ]] ||
         ! mkdir -p "$x86_package_cache" ||
         [[ "$(cd "$x86_package_cache" && pwd -P)" != "$x86_package_cache" ]]; then
        echo "golden x86_64 warm: skipped (isolated directory unavailable)"
        exit "$status"
      fi
      # Use the existing checksum-keyed package preparation and resolver.
      # If a seed is available, clone it just as the required arm does.
      if [[ ! -d "$x86_source_packages/checkouts" && -n "$resolved_key" && -d "$read_seed_dir/SourcePackages" ]]; then
        if ! cp -cR "$read_seed_dir/SourcePackages/." "$x86_source_packages/" ||
           ! python3 -I scripts/ci/swiftpm_seed_rebase.py "$x86_source_packages"; then
          rm -rf -- "$x86_source_packages"
          echo "golden x86_64 warm: skipped (isolated package seed unavailable)"
          exit "$status"
        fi
      fi
      if [[ "${CMUX_GOLDEN_SKIP_SPM_SEED:-0}" != 1 ]]; then
        swiftpm_seed_package_cache "$PWD" "$x86_package_cache" >> "$x86_log" 2>&1 || true
      fi
      if ! python3 -I scripts/ci/swiftpm_prefetch_binary_artifacts.py --prepare-app-ffi \
          Packages/macOS/CmuxNext "$x86_source_packages" >> "$x86_log" 2>&1; then
        echo "golden x86_64 warm: skipped (isolated FFI preparation failed)"
        exit "$status"
      fi
    fi
    echo "golden x86_64 warm layout: $x86_layout"
    set +e
    env CMUX_FLEET_CAS_DERIVED_DATA="$x86_derived" CMUX_NEXT_TUI_MODE=deferred CMUX_SKIP_ZIG_BUILD=1 CMUX_WEB_BUNDLES_OPTIONAL=1 \
      ./scripts/ci/run-xcodebuild-with-diagnostics.sh -- \
      xcodebuild -skipPackagePluginValidation -scheme cmux -configuration Release -derivedDataPath "$x86_derived" \
        -destination 'generic/platform=macOS' \
        ${xcode_jobs[@]+"${xcode_jobs[@]}"} \
        -clonedSourcePackagesDirPath "$x86_source_packages" -packageCachePath "$x86_package_cache" \
        ARCHS=x86_64 ONLY_ACTIVE_ARCH=NO COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO \
        "OTHER_SWIFT_FLAGS=\$(inherited) $CMUX_NIGHTLY_NEXT_SWIFT_DEFINES" \
        ${x86_cache_settings[@]+"${x86_cache_settings[@]}"} \
        ${size_opt_args[@]+"${size_opt_args[@]}"} \
        build 2>&1 | tee -a "$x86_log"
    x86_status=${PIPESTATUS[0]}
    set -e
    x86_hits="$(grep -oE '[0-9]+ *(hits? *)?/ *[0-9]+ +cacheable tasks?' "$x86_log" 2>/dev/null | tail -n 1 || true)"
    echo "golden x86_64 warm: exit $x86_status; seconds=$((SECONDS - x86_start)); layout=$x86_layout; cache: ${x86_hits:-no cacheable-tasks line}" | tee -a "$x86_log" || true
  else
    echo "golden x86_64 warm: skipped (cannot open optional log)"
  fi
elif [[ "$status" == 0 ]]; then
  echo "golden x86_64 warm: skipped (disabled or shared cache unavailable)"
fi
exit "$status"
