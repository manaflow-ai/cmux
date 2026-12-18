# shellcheck shell=bash
# Canonical Swift Release compile flags shared across Nightly, RC, Stable (release.yml),
# Golden (nightly-golden-compile.sh), and the Nightly compilation cache warmer
# (refresh-universal-compilation-cache.sh) so all Release builds share one Xcode
# CompilationCache / Fleet CAS keyspace and identical binary optimization.
#
# Emits one xcodebuild build setting per line:
#   - SWIFT_OPTIMIZATION_LEVEL=-Osize with hot targets at -O (swift-size-opt.sh)
#   - OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_BLOCKING_CHECKS (nightly-swift-defines.sh) when
#     BlockingViolationTable runtime-gates activation on bundle identity (isEnabledForReleaseChecks),
#     so RC (com.cmuxterm.app.rc) and Stable (com.cmuxterm.app) stay quiet at runtime while
#     reusing Nightly compilation cache entries
#   - COMPILER_INDEX_STORE_ENABLE=NO (unused on CI; keeps compiler args aligned across lanes)

cmux_release_swift_defines() {
  local repo_root="${1:-.}"
  local blocking_table="$repo_root/Packages/macOS/CmuxNext/Sources/CmuxNextCompat/Threading/BlockingViolationTable.swift"
  local defines_lib="$repo_root/scripts/cmux-next/lib/nightly-swift-defines.sh"
  if [[ -f "$defines_lib" ]] && grep -q "isEnabledForReleaseChecks" "$blocking_table" 2>/dev/null; then
    # shellcheck source=scripts/cmux-next/lib/nightly-swift-defines.sh
    source "$defines_lib"
    printf '%s\n' "${CMUX_NIGHTLY_NEXT_SWIFT_DEFINES:-}"
  fi
}

cmux_release_swift_xcodebuild_args() {
  local repo_root="${1:-.}"
  local size_opt_lib="$repo_root/scripts/cmux-next/lib/swift-size-opt.sh"
  local defines=""
  if [[ -f "$size_opt_lib" ]]; then
    # shellcheck source=scripts/cmux-next/lib/swift-size-opt.sh
    source "$size_opt_lib"
    swift_size_opt_xcodebuild_args
  fi
  defines="$(cmux_release_swift_defines "$repo_root")"
  if [[ -n "$defines" ]]; then
    # shellcheck disable=SC2016 # $(inherited) is an Xcode build setting, not a shell expansion
    printf '%s\n' "OTHER_SWIFT_FLAGS=\$(inherited) $defines"
  fi
  printf '%s\n' "COMPILER_INDEX_STORE_ENABLE=NO"
}
