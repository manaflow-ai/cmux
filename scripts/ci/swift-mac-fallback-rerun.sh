#!/usr/bin/env bash
# One row of swift-linux-packages.yml's Mac fallback, as a build-fleet step (`cmux-ci run --kinds mac`) from a fresh
# checkout of the commit on a mini the capacity ledger admits it to, beside the mini's other work. The mac-fallback
# job's runner only waits on it (Leo, 2026-11-29: a single-label runner must never hold a whole Mac; RFD 0030,
# "a runner is a slot that routes steps to machines granted by capacity").
#
#   swift-mac-fallback-rerun.sh suite PACKAGE_DIR TARGETS   the listed group's row: package-test-lane.sh suite
#   swift-mac-fallback-rerun.sh whole PACKAGE_DIR [FILTER]  a portable group's package: build with its tests, then
#                                                           swift test (with --filter FILTER when given)
#
# Exit status is the row's: 0 passed on the Mac (a Linux-specific failure), else failed here too.
set -uo pipefail

kind="${1:-}"
package="${2:-}"
extra="${3:-}"
kit=cmux-next-ios/CmuxMobileKit
# decode-extra-begin
# A filter with characters the controller's ci-step args refuse (`|`, `[`, `*`) comes base64 under a b64: prefix
# (swift-linux-packages.yml's mac-fallback; tests/test_swift_linux_packages.py reads this block).
if [[ "$extra" == b64:* ]]; then
  extra="$(printf '%s' "${extra#b64:}" | python3 -I -c 'import base64, sys; sys.stdout.write(base64.b64decode(sys.stdin.read()).decode())')"
fi
# decode-extra-end

if [[ "$kind" != suite && "$kind" != whole ]]; then
  echo "swift-mac-fallback-rerun.sh: kind must be suite or whole (got '$kind')" >&2
  exit 2
fi
if ! [[ "$package" =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*$ ]] || [[ "$package" == *..* ]] || [ ! -f "$package/Package.swift" ]; then
  echo "swift-mac-fallback-rerun.sh: '$package' is not a package directory of this checkout" >&2
  exit 2
fi

if [ "$kind" = suite ]; then
  exec bash scripts/ci/package-test-lane.sh suite "$package" "$extra"
fi

# The pool's pinned Xcode, as package-test-lane.sh's select_xcode reads it (no xcode-select: the mini's other work
# keeps its own).
if [ -z "${DEVELOPER_DIR:-}" ]; then
  env_file="$(mktemp "${TMPDIR:-/tmp}/xcode-env.XXXXXX")"
  GITHUB_ENV="$env_file" CMUX_CI_SKIP_XCODE_SELECT=1 ./scripts/select-ci-xcode.sh || exit 1
  DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$env_file" | tail -n 1)"
  [ -n "$DEVELOPER_DIR" ] || { echo "swift-mac-fallback-rerun.sh: select-ci-xcode.sh chose no Xcode" >&2; exit 1; }
  export DEVELOPER_DIR
fi

# Source swift-test-debug-info.sh early so both the prismd AC probe and swift build/test use the exact same flags.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
debug_info_script="$script_dir/swift-test-debug-info.sh"
build_args=()
test_build_args=()
if [ -f "$debug_info_script" ]; then
  # shellcheck source=scripts/ci/swift-test-debug-info.sh
  source "$debug_info_script" || exit 2
  build_args=(${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"})
  test_build_args=(${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"})
elif [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
  build_args=(--jobs "$CMUX_CI_CPU_BUDGET")
fi

# Fail-open cross-commit overlay-aware prismd L1 AC for `whole` fallback reruns: avoids re-running
# 5-78 min Mac fallback builds/tests (FFI restore, SwiftPM resolve, swift build, swift test) when the
# exact package closure, script bytes, filter, and Xcode/Swift toolchain already passed.
fallback_prism_state=""
fallback_prism_filter=""
fallback_cleanup_prism() {
  [ -z "$fallback_prism_state" ] || rm -f "$fallback_prism_state"
}
trap fallback_cleanup_prism EXIT
if [ -f "$script_dir/reuse_package_results.py" ]; then
  has_tests=0
  [ -d "$package/Tests" ] && has_tests=1
  fallback_prism_filter="$(python3 -I - "${BASH_SOURCE[0]}" "$extra" "$has_tests" <<'PY' 2>/dev/null || true
import hashlib, pathlib, sys
script_bytes = pathlib.Path(sys.argv[1]).read_bytes()
h = hashlib.sha256()
h.update(script_bytes)
h.update(b"\0")
h.update(sys.argv[2].encode("utf-8"))
h.update(b"\0")
h.update(sys.argv[3].encode("utf-8"))
print(f"mac-fallback-whole:{h.hexdigest()[:16]}")
PY
)"
  if [ -n "$fallback_prism_filter" ]; then
    fallback_prism_state="$(mktemp "${TMPDIR:-/tmp}/mac-fallback-prism-state.XXXXXX")"
    fallback_prism_hits="$(mktemp "${TMPDIR:-/tmp}/mac-fallback-prism-hits.XXXXXX")"
    python3 -I "$script_dir/reuse_package_results.py" \
      --repo "$PWD" --package "$package" \
      --state "$fallback_prism_state" --hits-out "$fallback_prism_hits" \
      --filter "$fallback_prism_filter" \
      --suite-config debug \
      --suite-debug-info "${CMUX_SWIFT_TEST_DEBUG_INFO:-none}" \
      --suite-index-store "${CMUX_SWIFT_TEST_INDEX_STORE:-off}" \
      --suite-sanitize "${CMUX_SWIFT_SANITIZE:-}" \
      --overlay-scope mac-fallback \
      --suite-check >/dev/null 2>&1 || true
    if [ -s "$fallback_prism_hits" ] && grep -qxF "$fallback_prism_filter" "$fallback_prism_hits"; then
      echo "swift-mac-fallback-rerun: prismd L1 AC hit ($package, $fallback_prism_filter)" >&2
      rm -f "$fallback_prism_hits"
      exit 0
    fi
    rm -f "$fallback_prism_hits"
  fi
fi

# Source swiftpm-binary-module-guard.sh early so CmuxMobileKit can overlap binary-artifact prefetching
# (reads only Package.swift/Package.resolved) with FFI cache restore/build.
guard_script="$script_dir/swiftpm-binary-module-guard.sh"
has_guard=0
if [ -f "$guard_script" ]; then
  # shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
  source "$guard_script" || exit 2
  has_guard=1
fi

# CmuxMobileKit's binary target is gitignored; the worker's source-keyed cache gives it in seconds, a miss builds it
# (as package-test-lane.sh's ensure_mobile_link_ffi does).
prefetched_with_ffi=0
if [ "$package" = "$kit" ] && [ ! -f "$kit/Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist" ]; then
  export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin"
  work="$(mktemp -d "${TMPDIR:-/tmp}/kit-ffi.XXXXXX")"
  prefetch_pid=""
  if [ "$has_guard" -eq 1 ] && declare -F swiftpm_seed_binary_artifacts >/dev/null 2>&1; then
    swiftpm_seed_binary_artifacts "$package" >"$work/prefetch.log" 2>&1 &
    prefetch_pid=$!
  fi
  ffi_ok=1
  key="$(python3 -I scripts/ci/ios_ffi_cache.py key "$PWD" "$work/inputs.json" 2>"$work/key.log")" || key=""
  if ! { [[ "$key" =~ ^[0-9a-f]{64}$ ]] && python3 -I scripts/ci/ios_ffi_cache.py restore "$PWD" "$key" "$work/inputs.json" >"$work/restore.log" 2>&1 \
    && [ -f "$kit/Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist" ]; }; then
    ffi_probe=""
    if [[ "$key" =~ ^[0-9a-f]{64}$ ]]; then
      python3 -I scripts/ci/ios_ffi_cache.py probe "$work/inputs.json" "$work/tip.json" >>"$work/ffi-cache.log" 2>&1 &
      ffi_probe=$!
    fi
    rm -f "$work/ffi-build.rc"
    ffi_rc=0
    JOBS="${JOBS:-8}" python3 -I scripts/ci/ios_ffi_cache.py build "$PWD" "$work/ffi-build.rc" bash cmux-next-ios/rust/scripts/build-xcframework.sh || ffi_rc=$?
    if [ -f "$work/ffi-build.rc" ]; then
      ffi_rc="$(cat "$work/ffi-build.rc")"
    else
      ffi_rc=0
      JOBS="${JOBS:-8}" bash cmux-next-ios/rust/scripts/build-xcframework.sh || ffi_rc=$?
    fi
    if [ "$ffi_rc" -ne 0 ]; then
      ffi_ok=0
      if [ -n "$ffi_probe" ]; then
        kill "$ffi_probe" 2>/dev/null || true
        wait "$ffi_probe" 2>/dev/null || true
      fi
    elif [ -n "$ffi_probe" ]; then
      probe_rc=0
      wait "$ffi_probe" || probe_rc=$?
      [ "$probe_rc" -eq 0 ] || rm -f "$work/tip.json"
      python3 -I scripts/ci/ios_ffi_cache.py store "$PWD" "$work/inputs.json" "$work/tip.json" >>"$work/ffi-cache.log" 2>&1 || true
    fi
  fi
  if [ -n "$prefetch_pid" ]; then
    prefetch_rc=0
    wait "$prefetch_pid" || prefetch_rc=$?
    [ ! -s "$work/prefetch.log" ] || cat "$work/prefetch.log"
    [ "$prefetch_rc" -ne 0 ] || prefetched_with_ffi=1
  fi
  rm -rf "$work"
  [ "$ffi_ok" -eq 1 ] || exit 1
fi

# Seed SwiftPM's shared binary-artifact cache (MAC_STORE) and resolve with retry/auth before compiling:
# without this, packages with remote binary targets (e.g. CmuxSentryTelemetry's 759 MB sentry-cocoa zips)
# re-download from GitHub via NSURLSession on every fallback rerun instead of hard-linking from cache.
if [ "$has_guard" -eq 1 ]; then
  resolve_rc=0
  if [ "$prefetched_with_ffi" -eq 1 ]; then
    CMUX_SWIFTPM_SEED_ARTIFACTS=0 swiftpm_resolve_package "$package" || resolve_rc=$?
  else
    swiftpm_resolve_package "$package" || resolve_rc=$?
  fi
  [ "$resolve_rc" -ne 75 ] || exit 75
fi

fallback_record_prism() {
  if [ -n "$fallback_prism_state" ] && [ -s "$fallback_prism_state" ] && [ -n "$fallback_prism_filter" ] && [ -f "$script_dir/reuse_package_results.py" ]; then
    python3 -I "$script_dir/reuse_package_results.py" \
      --repo "$PWD" --state "$fallback_prism_state" --suite-record "$fallback_prism_filter" >/dev/null 2>&1 || true
  fi
}

filter=()
[ -z "$extra" ] || filter=(--filter "$extra")
# Swift Testing's width: the cores, as package-test-lane.sh caps it (tests/test_ci_kit_test_width.py).
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(sysctl -n hw.physicalcpu 2>/dev/null || echo 4)}"
swift build --package-path "$package" --build-tests ${build_args[@]+"${build_args[@]}"} || exit 1
if [ ! -d "$package/Tests" ]; then
  fallback_record_prism
  exit 0
fi
test_rc=0
swift test --package-path "$package" --skip-build --parallel ${test_build_args[@]+"${test_build_args[@]}"} ${filter[@]+"${filter[@]}"} || test_rc=$?
if [ "$test_rc" -eq 0 ]; then
  fallback_record_prism
fi
exit "$test_rc"
