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

# CmuxMobileKit's binary target is gitignored; the worker's source-keyed cache gives it in seconds, a miss builds it
# (as package-test-lane.sh's ensure_mobile_link_ffi does).
if [ "$package" = "$kit" ] && [ ! -f "$kit/Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist" ]; then
  export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin"
  work="$(mktemp -d "${TMPDIR:-/tmp}/kit-ffi.XXXXXX")"
  key="$(python3 -I scripts/ci/ios_ffi_cache.py key "$PWD" "$work/inputs.json" 2>"$work/key.log")" || key=""
  if ! { [[ "$key" =~ ^[0-9a-f]{64}$ ]] && python3 -I scripts/ci/ios_ffi_cache.py restore "$PWD" "$key" >"$work/restore.log" 2>&1 \
    && [ -f "$kit/Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist" ]; }; then
    JOBS="${JOBS:-8}" bash cmux-next-ios/rust/scripts/build-xcframework.sh || exit 1
  fi
fi

# Seed SwiftPM's shared binary-artifact cache (MAC_STORE) and resolve with retry/auth before compiling:
# without this, packages with remote binary targets (e.g. CmuxSentryTelemetry's 759 MB sentry-cocoa zips)
# re-download from GitHub via NSURLSession on every fallback rerun instead of hard-linking from cache.
guard_script="$(dirname "${BASH_SOURCE[0]}")/swiftpm-binary-module-guard.sh"
if [ -f "$guard_script" ]; then
  # shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
  source "$guard_script" || exit 2
  resolve_rc=0
  swiftpm_resolve_package "$package" || resolve_rc=$?
  [ "$resolve_rc" -ne 75 ] || exit 75
fi

jobs_args=()
if [[ "${CMUX_CI_CPU_BUDGET:-}" =~ ^[1-9][0-9]*$ ]]; then
  jobs_args=(--jobs "$CMUX_CI_CPU_BUDGET")
fi

filter=()
[ -z "$extra" ] || filter=(--filter "$extra")
# Swift Testing's width: the cores, as package-test-lane.sh caps it (tests/test_ci_kit_test_width.py).
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(sysctl -n hw.physicalcpu 2>/dev/null || echo 4)}"
swift build --package-path "$package" --build-tests ${jobs_args[@]+"${jobs_args[@]}"} || exit 1
[ -d "$package/Tests" ] || exit 0
swift test --package-path "$package" --skip-build --parallel ${filter[@]+"${filter[@]}"}
