#!/usr/bin/env bash
# Compile the cmux-next package (scheme CmuxNextApp and everything
# it links) in the Release configuration with the Xcode the nightly uses, the
# way the nightly app build compiles it: xcodebuild, -O, whole-module.
#
# Why: `swift build --build-tests` (Debug) and the local Xcode 27 accept code
# that Swift 6.2 (Xcode 26) rejects in Release, for example a class whose
# isolation comes only from `.defaultIsolation(MainActor.self)` and that has an
# `isolated deinit`, or newer type inference. Those failures then appear only
# in the nightly, about 20 minutes in. This compiles one architecture, so it is
# a compile check, not a universal build.
#
# Xcode: DEVELOPER_DIR when set (CI sets it with scripts/select-ci-xcode.sh),
# else CMUX_RELEASE_COMPILE_XCODE (an .app path), else
# /Applications/Xcode_<version>.app for the macOS 26 pool pin in
# scripts/ci/xcode-pins.txt (the nightly's Xcode). Other Xcode 26 releases are
# not equivalent: Xcode 26.3 rejects `Bundle.module` in nonisolated code that
# Xcode 26.6 accepts. Package.swift needs tools 6.2, so Swift 6.0 (the
# legacy-app rule in skills/cmux-architecture/references/swift-6-0-compatibility.md)
# does not apply to this package.
#
# Usage: scripts/cmux-next/check-release-compile.sh [--archs arm64|x86_64] [--debug] [--bench-hooks | --nightly] [derived-data-path]
#   --debug: the Debug configuration instead of Release (after --archs).
#   --nightly: compile what a cmux NEXT Nightly compiles: Release with lib/nightly-swift-defines.sh
#   (-DCMUX_BLOCKING_CHECKS), the defines .github/workflows/nightly.yml adds for track nightly-next,
#   and its -Osize with hot targets at -O (lib/swift-size-opt.sh).
#   --archs: the architecture to compile (default arm64). nightly-next ships an
#   x86_64 app too, so `--archs x86_64` checks the Intel compile the same way.
#   --bench-hooks: compile the bench configuration (`reload.sh --config bench`): Release with
#   -DCMUX_BENCH_HOOKS -DCMUX_BLOCKING_CHECKS and no DEBUG (lib/bench-swift-defines.sh, shared with
#   reload.sh), so code under `#if DEBUG || CMUX_BENCH_HOOKS` or `#if DEBUG || CMUX_BLOCKING_CHECKS`
#   that reaches a DEBUG-only symbol fails here instead of in a perf sweep's build (or a Nightly's).
#   default derived data: a new directory, removed when the script ends: in a
#   fleet step in the step's own job directory on the work volume, elsewhere in
#   $TMPDIR (lib/build-scratch.sh; a fleet step's TMPDIR is a small disk image,
#   which a Release DerivedData outgrew). Never a host-shared fixed path: explicit precompiled
#   modules (SwiftExplicitPrecompiledModules/*.pcm) are keyed by the compile
#   arguments, not by header content, so a kept DerivedData reused a CCmuxRdFFI
#   module built from an older CCmuxAppFFI xcframework header and failed with
#   "cmux_rd_ffi.h has been modified since the module file was built"
#   (cmuxs-Mac-mini-4, 2026-10-06). A per-checksum key would not cover
#   path-based or remote-package binary targets, and two steps on one host
#   would share one build database. Downloaded packages and binary artifacts
#   stay warm in SwiftPM's own content-addressed cache. A caller that passes a
#   path owns it and keeps it. CI uses a worker/workspace/toolchain-specific
#   Release path on owned runners; the binary-module guard and the one-time
#   stale-module recovery keep it correct as in check-cmux-scheme-compile.sh.
# CMUX_NEXT_RELEASE_XCODE_SETTINGS: extra xcodebuild settings, one KEY=VALUE per
#   line. release-compile-fleet-cas.sh passes the fleet compile cache's settings
#   here. A failed build whose log shows the cache failing (not the code) builds
#   once more without them (lib/compilation-cache.sh cmux_next_cas_failed).
set -euo pipefail

# xcodebuild compiles the app: fleet or GitHub runner only.
# shellcheck source-path=SCRIPTDIR source=lib/fleet-only.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/fleet-only.sh"
cmux_next_require_fleet check-release-compile.sh "xcodebuild" "cmux-next Release compile (Xcode 26)"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
orig_args=("$@")
archs=arm64
if [[ "${1:-}" == --archs ]]; then
  case "${2:-}" in
    arm64|x86_64) archs="$2" ;;
    *) echo "check-release-compile: --archs takes arm64 or x86_64, got '${2:-}'" >&2; exit 2 ;;
  esac
  shift 2
fi
configuration=Release
if [[ "${1:-}" == --debug ]]; then
  # The Debug configuration (what a dogfood build compiles); `cmux-ci compile-check --mac` without --release.
  configuration=Debug
  shift
fi
swift_other_flags='$(inherited)'
bench_label=''
size_opt_settings=()
if [[ "${1:-}" == --bench-hooks ]]; then
  # The same flags reload.sh --config bench passes (SWIFT_OTHER_FLAGS), from one shared file.
  # shellcheck source=lib/bench-swift-defines.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lib/bench-swift-defines.sh"
  swift_other_flags+=" $CMUX_BENCH_SWIFT_DEFINES"
  bench_label=", bench hooks ($CMUX_BENCH_SWIFT_DEFINES)"
  shift
elif [[ "${1:-}" == --nightly ]]; then
  # shellcheck source=lib/nightly-swift-defines.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lib/nightly-swift-defines.sh"
  swift_other_flags+=" $CMUX_NIGHTLY_NEXT_SWIFT_DEFINES"
  bench_label=", nightly ($CMUX_NIGHTLY_NEXT_SWIFT_DEFINES, -Osize with hot targets at -O)"
  shift
fi
if [[ "$configuration" == Release && -f "$(dirname "${BASH_SOURCE[0]}")/lib/swift-size-opt.sh" ]]; then
  # Align every Release build (PR release-compile, --bench-hooks, and --nightly) with
  # app-build-release.sh, nightly-golden-compile.sh, release.yml, ci-macos.yml, reload.sh --release,
  # and check-cmux-scheme-compile.sh (-Osize with hot targets at -O) so Release compiles share
  # Xcode CAS keys across channels (--debug stays unoptimized).
  # shellcheck source=lib/swift-size-opt.sh
  source "$(dirname "${BASH_SOURCE[0]}")/lib/swift-size-opt.sh"
  while IFS= read -r setting; do size_opt_settings+=("$setting"); done < <(swift_size_opt_xcodebuild_args)
fi
if [[ "${1:-}" == --function-timings ]]; then
  # Disposable explorer instrumentation: opt in after --nightly/--bench-hooks.
  # Keep the complete compiler output as a fleet artifact, including sub-200ms bodies.
  swift_other_flags+=' -Xfrontend -debug-time-function-bodies'
  export CMUX_SWIFT_TYPECHECK_DIAGNOSTICS=1
  export CMUX_BUILD_METRICS_DIR="$repo_root/.build/swift-function-timings"
  echo "check-release-compile: full function-body type-check timing enabled"
  shift
fi
if [[ "${CMUX_SWIFT_TYPECHECK_DIAGNOSTICS:-0}" == "1" ]]; then
  # Keep the threshold high enough for a focused profile: the emitted warnings
  # identify the functions and expressions worth fixing without changing the
  # compiler's dependency decisions or optimization mode.
  swift_other_flags+=' -Xfrontend -warn-long-function-bodies=200 -Xfrontend -warn-long-expression-type-checking=200 -driver-time-compilation'
  echo "check-release-compile: Swift type-check diagnostics enabled (200ms threshold)"
fi
# A host wired to the fleet compile cache (its fleet-cas node's socket is there) builds through
# release-compile-fleet-cas.sh whoever called this script: a workflow or `cmux-ci run --script` that names
# this script directly gets the cache too, with its own flags and path. The wrapper sets
# CMUX_NEXT_RELEASE_CAS_ROUTED for the call it makes back here. Off: CMUX_NEXT_RELEASE_FLEET_CAS=off.
# A host with no node (an AWS Mac) builds as it always did. tests/test_release_compile_cas_routing.py
# holds every caller of this script to this.
cas_wrapper="$(dirname "${BASH_SOURCE[0]}")/release-compile-fleet-cas.sh"
if [[ -z "${CMUX_NEXT_RELEASE_CAS_ROUTED:-}" && "${CMUX_NEXT_RELEASE_FLEET_CAS:-read}" != off && -x "$cas_wrapper" \
      && -S "${FLEET_CAS_ROOT:-/Users/Shared/cmux-build-fleet/xcode}/fleet-cas.sock" ]] && (( $# <= 1 )); then
  route_flags=(${orig_args[@]+"${orig_args[@]}"})
  (( $# == 0 )) || unset 'route_flags[${#route_flags[@]}-1]'
  CMUX_NEXT_RELEASE_FLAGS="$(printf '%s\n' ${route_flags[@]+"${route_flags[@]}"})"
  export CMUX_NEXT_RELEASE_FLAGS
  export CMUX_NEXT_RELEASE_FLEET_CAS="${CMUX_NEXT_RELEASE_FLEET_CAS:-read}"
  exec "$cas_wrapper" ${1:+"$1"}
fi
# --archs and --bench-hooks come first; anything else after the path would be ignored silently.
if (( $# > 1 )); then
  echo "check-release-compile: usage: check-release-compile.sh [--archs arm64|x86_64] [--debug] [--bench-hooks | --nightly] [derived-data-path]" >&2
  exit 2
fi
# shellcheck source=lib/build-scratch.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/build-scratch.sh"
kept_path=0
if [[ -n "${1:-}" ]]; then
  derived_data="$1"
  kept_path=1
elif [[ -n "${CMUX_DERIVED_DATA_SLOT:-}" ]]; then
  # The runner's per-stream DerivedData slot (glaeda disk registry): kept, never removed.
  derived_data="$CMUX_DERIVED_DATA_SLOT"
  kept_path=1
else
  derived_data="$(cmux_next_build_scratch_dir cmux-next-release-compile)"
fi
echo "check-release-compile: DerivedData $derived_data ($(cmux_next_free_space_line "$derived_data"))"
metrics_dir="${CMUX_BUILD_METRICS_DIR:-}"
if [[ -n "$metrics_dir" ]]; then
  if mkdir -p "$metrics_dir"; then
    log=""
  else
    echo "warning: cannot create CMUX_BUILD_METRICS_DIR=$metrics_dir; continuing without timing artifacts" >&2
    metrics_dir=""
    log="$(mktemp -t cmux-next-release-build.XXXXXX.log)"
  fi
else
  log="$(mktemp)"
fi
if (( kept_path )); then
  [[ -n "$metrics_dir" ]] || trap 'rm -f "$log"' EXIT
else
  if [[ -n "$metrics_dir" ]]; then
    trap 'rm -rf -- "$derived_data"' EXIT
  else
    trap 'rm -f "$log"; rm -rf -- "$derived_data"' EXIT
  fi
fi
compile_command=("$repo_root/scripts/ci/run-xcodebuild-with-diagnostics.sh" --)
if [[ -f "$repo_root/scripts/lib/xcodebuild_env.py" ]]; then
  compile_command=(python3 -I "$repo_root/scripts/lib/xcodebuild_env.py" -- "${compile_command[@]}")
fi
compile_cache_adapter="$repo_root/scripts/ci/lib/compile-output-cache.sh"
if [[ -f "$compile_cache_adapter" ]]; then
  # shellcheck source=scripts/ci/lib/compile-output-cache.sh
  source "$compile_cache_adapter"
  compile_command=(cmux_compile_cache_run next-pr "$repo_root" "$derived_data/Build/Products/$configuration" . -- "${compile_command[@]}")
fi
build_attempt=0
extra_settings=()
while IFS= read -r setting; do
  [[ -n "$setting" ]] || continue
  if [[ "$setting" =~ ^(SWIFT|CLANG)_OTHER_PREFIX_MAPPINGS=(/[^[:space:]=]+=/\^[A-Za-z0-9_.-]+)( /[^[:space:]=]+=/\^[A-Za-z0-9_.-]+)*$ ]]; then
    :
  elif [[ ! "$setting" =~ ^[A-Z][A-Z0-9_]*=[^[:space:]]*$ ]]; then
    echo "check-release-compile: CMUX_NEXT_RELEASE_XCODE_SETTINGS line is not KEY=VALUE: '$setting'" >&2
    exit 2
  fi
  extra_settings+=("$setting")
done < <(printf '%s\n' "${CMUX_NEXT_RELEASE_XCODE_SETTINGS:-}")

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  xcode_app="${CMUX_RELEASE_COMPILE_XCODE:-}"
  if [[ -z "$xcode_app" ]]; then
    pinned="$(awk '$1 == "26" { print $2 }' "$repo_root/scripts/ci/xcode-pins.txt")"
    xcode_app="/Applications/Xcode_${pinned}.app"
  fi
  if [[ ! -d "$xcode_app" ]]; then
    echo "check-release-compile: $xcode_app is not installed. Install it, set CMUX_RELEASE_COMPILE_XCODE, or rely on the CI job 'cmux-next Release compile (Xcode 26)'" >&2
    exit 2
  fi
  export DEVELOPER_DIR="$xcode_app/Contents/Developer"
fi

echo "check-release-compile: $(xcodebuild -version | tr '\n' ' ')(ARCHS=$archs, $configuration$bench_label)"
# When invoked directly without explicit CMUX_NEXT_RELEASE_XCODE_SETTINGS (e.g. hourly release-compile
# steps on CI Macs), auto-enable Xcode content-addressed compilation caching so throwaway scratch
# DerivedData directories replay unchanged Swift/Clang compile jobs instead of cold-recompiling ~1,880
# files (~14+ Mac-min). On hosts with a live fleet-cas daemon we attach the remote plugin; on hosts
# without one (e.g. AWS Macs) we use a persistent local CAS under $CI_SHARED_CACHE_DIR when Xcode >= 27
# supports path-portable *_OTHER_PREFIX_MAPPINGS (or when building in a kept DerivedData path).
if [[ -z "${CMUX_NEXT_RELEASE_XCODE_SETTINGS:-}" && "${#extra_settings[@]}" -eq 0 \
    && "${CMUX_CI_DISABLE_COMPILATION_CACHE:-}" != 1 && "${CMUX_NEXT_RELEASE_AUTO_CAS:-1}" != 0 \
    && -f "$repo_root/scripts/cmux-next/lib/compilation-cache.sh" ]]; then
  # shellcheck source=lib/compilation-cache.sh
  source "$repo_root/scripts/cmux-next/lib/compilation-cache.sh"
  mkdir -p "$derived_data"
  cas_real_dd="$(cd "$derived_data" && pwd -P)"
  cas_real_repo="$(cd "$repo_root" && pwd -P)"
  fleet_plugin_lines=()
  while IFS= read -r setting; do
    [[ -n "$setting" ]] && fleet_plugin_lines+=("$setting")
  done < <(cmux_next_fleet_cas_plugin_settings)
  if (( ${#fleet_plugin_lines[@]} > 0 )); then
    while IFS= read -r setting; do
      [[ -n "$setting" ]] && extra_settings+=("$setting")
    done < <(cmux_next_cas_settings "$cas_real_dd" "$cas_real_repo")
    extra_settings+=("${fleet_plugin_lines[@]}")
    echo "check-release-compile: auto-enabled fleet-cas compilation cache"
  elif [[ -n "${CI_SHARED_CACHE_DIR:-${CMUX_CI_CACHE_DIR:-}}" ]]; then
    cas_xcode_major=""
    cas_dev_dir="${DEVELOPER_DIR:-}"
    [[ -n "$cas_dev_dir" ]] || cas_dev_dir="$(xcode-select -p 2>/dev/null || true)"
    if [[ -n "$cas_dev_dir" && -f "$cas_dev_dir/../version.plist" ]]; then
      cas_xcode_major="$(sed -n "/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\([0-9][0-9]*\).*/\1/p;}" "$cas_dev_dir/../version.plist" | head -n 1)"
    fi
    if (( kept_path )) || [[ -n "$cas_xcode_major" && "$cas_xcode_major" =~ ^[0-9]+$ && "$cas_xcode_major" -ge 27 ]]; then
      local_cas_path="${CI_SHARED_CACHE_DIR:-$CMUX_CI_CACHE_DIR}"
      local_cas_path="${local_cas_path%/}/xcode-release-cas"
      if mkdir -p "$local_cas_path" 2>/dev/null && [[ -w "$local_cas_path" ]]; then
        while IFS= read -r setting; do
          [[ -n "$setting" ]] && extra_settings+=("$setting")
        done < <(cmux_next_cas_settings "$cas_real_dd" "$cas_real_repo")
        extra_settings+=("COMPILATION_CACHE_CAS_PATH=$local_cas_path")
        echo "check-release-compile: auto-enabled local compilation cache at $local_cas_path"
      fi
    fi
  fi
fi
cd "$repo_root/Packages/macOS/CmuxNext"
build() {
  build_attempt=$((build_attempt + 1))
  if [[ -n "$metrics_dir" ]]; then
    log="$metrics_dir/xcodebuild-attempt-${build_attempt}.log"
  fi
  "${compile_command[@]}" \
    xcodebuild -skipPackagePluginValidation -scheme CmuxNextApp -configuration "$configuration" \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$derived_data" \
    -packageCachePath "$derived_data/SourcePackages/.package-cache" \
    ${package_update_args[@]+"${package_update_args[@]}"} \
    ARCHS="$archs" ONLY_ACTIVE_ARCH=NO \
    COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO \
    DEBUG_INFORMATION_FORMAT=dwarf DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO \
    OTHER_SWIFT_FLAGS="$swift_other_flags" \
    ${size_opt_settings[@]+"${size_opt_settings[@]}"} \
    ${extra_settings[@]+"${extra_settings[@]}"} \
    -showBuildTimingSummary build 2>&1 | tee "$log"
  return "${PIPESTATUS[0]}"
}
SECONDS=0
# -skipPackageUpdates once the guard resolved every pin from the kept packages
# (xcode_binary_module_guard_offline): the build then asks github.com for nothing.
package_update_args=()
# The job's token for github.com package fetches (CMUX_GITHUB_GIT_TOKEN, the
# workflow passes github.token): anonymous ones share the office's per-address
# limit (scripts/ci/swiftpm-binary-module-guard.sh, github_git_auth_env).
# shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
source "$repo_root/scripts/ci/swiftpm-binary-module-guard.sh"
github_git_auth_env
# Seed this build's isolated -packageCachePath from the host's checksum-keyed
# SwiftPM binary-artifact store (matching app-build-release.sh, nightly-golden-compile.sh,
# and compile-app-host-test-product.sh) so Release/bench/nightly compile checks reuse
# cached binary xcframeworks without re-downloading them from GitHub.
if [[ "${CMUX_SWIFTPM_SKIP_SEED:-0}" != 1 && ( "${GITHUB_ACTIONS:-}" == "true" || "${CI:-}" == "true" || -n "${CMUX_SWIFTPM_ARTIFACT_STORE:-}" ) ]] \
    && [[ -f "$repo_root/scripts/ci/lib/swiftpm-seed.sh" ]]; then
  # shellcheck source=scripts/ci/lib/swiftpm-seed.sh
  source "$repo_root/scripts/ci/lib/swiftpm-seed.sh"
  swiftpm_seed_package_cache "$repo_root" "$derived_data/SourcePackages/.package-cache"
fi
if (( kept_path )); then
  # A binary target's headers changed since the last build there: build cold
  # (scripts/ci/swiftpm-binary-module-guard.sh, xcode_binary_module_guard).
  xcode_binary_module_guard "$repo_root/Packages/macOS/CmuxNext" "$derived_data" -scheme CmuxNextApp || {
    guard_status=$?
    echo "${0##*/}: the packages did not resolve (exit $guard_status); no build ran" >&2
    exit "$guard_status"
  }
  [[ "${xcode_binary_module_guard_offline:-0}" != 1 ]] || package_update_args=(-skipPackageUpdates)
fi
cmux_next_record_build_start "$derived_data" 0 || echo "warning: could not record build start" >&2
status=0
build || status=$?
if (( status && ${#extra_settings[@]} )); then
  # shellcheck source=lib/compilation-cache.sh
  source "$repo_root/scripts/cmux-next/lib/compilation-cache.sh"
  if cmux_next_cas_failed "$log"; then
    echo "::warning::check-release-compile: the compilation cache failed (not the code); building once more without it"
    extra_settings=()
    status=0
    build || status=$?
  fi
fi
if (( status && kept_path )) && "$repo_root/scripts/cmux-next/stale-pcm-retry-needed.sh" "$log"; then
  echo "check-release-compile: stale precompiled modules in $derived_data; removing them and building again"
  "$repo_root/scripts/cmux-next/clear-stale-scheme-build-state.sh" "$derived_data"
  status=0
  build || status=$?
fi
if [[ -n "${CMUX_BUILD_METRICS_OUTPUT:-}" ]]; then
  cp -f "$log" "$derived_data/cmux-next-build.log" 2>/dev/null || true
  metrics_args=(--output "$CMUX_BUILD_METRICS_OUTPUT" --compile-seconds "$SECONDS" --build-log "$log")
  metrics_args+=(--compile-outcome "$([[ "$status" == 0 ]] && echo success || echo failure)")
  [[ -n "${CMUX_BUILD_METRICS_SUMMARY:-}" ]] && metrics_args+=(--summary "$CMUX_BUILD_METRICS_SUMMARY")
  python3 "$repo_root/scripts/ci/build_metrics.py" "$derived_data" "${metrics_args[@]}" \
    || echo "check-release-compile: warning: could not write build metrics" >&2
fi
if [[ "${CMUX_SWIFT_TYPECHECK_DIAGNOSTICS:-0}" == "1" && -n "${CMUX_BUILD_METRICS_DIR:-}" ]]; then
  python3 "$repo_root/scripts/ci/swift_typecheck_diagnostics.py" \
    --log "$log" \
    --output "$CMUX_BUILD_METRICS_DIR/typecheck.json" \
    --summary "$CMUX_BUILD_METRICS_DIR/summary.md" \
    || echo "check-release-compile: warning: could not write type-check diagnostics" >&2
fi
exit "$status"
