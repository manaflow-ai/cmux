#!/usr/bin/env bash
# nightly.yml refresh-compilation-cache: "Refresh universal nightly compilation cache". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
# The warmer only fills the Swift compilation cache; the Chromium
# engine is a prebuilt artifact the shipped build embeds itself.
# Bundle cmux-tui bundles none (deferred): this build only fills the cache.
# shellcheck source=scripts/ci/lib/fleet-cache-fallback.sh
source scripts/ci/lib/fleet-cache-fallback.sh
# shellcheck source=scripts/ci/lib/swiftpm-seed.sh
source scripts/ci/lib/swiftpm-seed.sh
swiftpm_seed_package_cache "$PWD" "$PWD/.spm-cache/.package-cache"
warm_build() {
  local derived_data="$PWD/build-universal"
  local fleet_cache_settings=()
  while IFS= read -r setting; do
    [[ -n "$setting" ]] && fleet_cache_settings+=("$setting")
  done < <(CMUX_FLEET_CAS_REPO_ROOT="$PWD" CMUX_FLEET_CAS_DERIVED_DATA="$derived_data" bash scripts/ci/fleet-compilation-cache.sh)

  # Keep local R2-saved build-universal/CompilationCache.noindex under refresh-bound-compilation-cache.sh's
  # 5 GiB save ceiling; size a managed fleet CAS with cmux_next_cas_limit_bytes (matching app-build-release.sh).
  local cas_limit_bytes=3221225472
  local cas_dir="" setting
  for setting in ${fleet_cache_settings[@]+"${fleet_cache_settings[@]}"}; do
    case "$setting" in COMPILATION_CACHE_CAS_PATH=*) cas_dir="${setting#*=}" ;; esac
  done
  if [[ -n "$cas_dir" && -f scripts/cmux-next/lib/compilation-cache.sh ]]; then
    # shellcheck source=scripts/cmux-next/lib/compilation-cache.sh
    source scripts/cmux-next/lib/compilation-cache.sh
    cas_limit_bytes="$(cmux_next_cas_limit_bytes "$cas_dir")"
  fi

  local size_opt_args=()
  if [[ -f scripts/cmux-next/lib/swift-size-opt.sh ]]; then
    # Match nightly-next, RC, and Release optimization (-Osize with hot targets at -O).
    # shellcheck source=scripts/cmux-next/lib/swift-size-opt.sh
    source scripts/cmux-next/lib/swift-size-opt.sh
    while IFS= read -r setting; do
      [[ -n "$setting" ]] && size_opt_args+=("$setting")
    done < <(swift_size_opt_xcodebuild_args)
  fi

  local swift_define_args=()
  if [[ -f scripts/cmux-next/lib/nightly-swift-defines.sh ]]; then
    # Match nightly-next, RC, and nightly-golden-compile (-DCMUX_BLOCKING_CHECKS).
    # shellcheck source=scripts/cmux-next/lib/nightly-swift-defines.sh
    source scripts/cmux-next/lib/nightly-swift-defines.sh
    if [[ -n "${CMUX_NIGHTLY_NEXT_SWIFT_DEFINES:-}" ]]; then
      # shellcheck disable=SC2016 # $(inherited) is expanded by Xcode, not bash
      swift_define_args+=("OTHER_SWIFT_FLAGS=\$(inherited) $CMUX_NIGHTLY_NEXT_SWIFT_DEFINES")
    fi
  fi

  CMUX_NEXT_TUI_MODE=deferred CMUX_NEXT_SKIP_CEF=1 CMUX_SKIP_ZIG_BUILD=1 xcodebuild -skipPackagePluginValidation -scheme cmux -configuration Release -derivedDataPath "$derived_data" \
    -destination 'generic/platform=macOS' \
    -clonedSourcePackagesDirPath .spm-cache \
    -packageCachePath "$PWD/.spm-cache/.package-cache" \
    -showBuildTimingSummary \
    ARCHS="arm64" \
    ONLY_ACTIVE_ARCH=YES \
    COMPILATION_CACHE_ENABLE_CACHING=YES \
    COMPILATION_CACHE_LIMIT_SIZE="$cas_limit_bytes" \
    "${fleet_cache_settings[@]}" \
    ${size_opt_args[@]+"${size_opt_args[@]}"} \
    ${swift_define_args[@]+"${swift_define_args[@]}"} \
    COMPILER_INDEX_STORE_ENABLE=NO \
    CODE_SIGNING_ALLOWED=NO ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon-Nightly build
}
cmux_fleet_cache_build scripts/ci "${RUNNER_TEMP:-/tmp}/refresh-compilation-cache-build.log" warm_build
