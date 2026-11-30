#!/usr/bin/env bash
# Tests kit_xcodebuild_test in scripts/ci/cmux-next-ios-sim.sh with a fake xcodebuild (no Xcode): a kept dd-test
# whose precompiled modules went stale (exit 65, "has been modified since the module file") is cleared and tested
# once more; any other failure (a real test failure) is not retried. Also fails when an `xcodebuild test` or
# `build-for-testing` in the script has no stale-module retry after it (the class: every kept DerivedData).
# Run: bash scripts/ci/tests/ios-sim-kit-test-stale-pcm.test.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
src="$here/../cmux-next-ios-sim.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fn="$(awk '/^kit_xcodebuild_test\(\) \{/,/^}/' "$src")"
[[ -n "$fn" ]] || { echo "FAIL: kit_xcodebuild_test not found in $src"; exit 1; }

# Every xcodebuild test/build-for-testing site: a stale-module retry within the 16 lines after it (or the 6 before:
# the retry's own second run), as in
# ui_build_for_testing / kit_xcodebuild_test (whose own retry follows).
missing="$(awk '
  /^[[:space:]]*#/ { next }
  { line[NR] = $0 }
  /xcodebuild (test|build-for-testing)( |$)/ { site[NR] = 1 }
  END {
    for (n in site) {
      ok = 0
      for (k = n - 6; k <= n + 16; k++) if (line[k] ~ /stale-pcm-retry-needed/) { ok = 1; break }
      if (!ok) print n ": " line[n]
    }
  }' "$src")"
[[ -z "$missing" ]] || { echo "FAIL: an xcodebuild test/build-for-testing with no stale-module retry after it:"; echo "$missing"; exit 1; }

run() { # CASE ERROR_LINE: the first run fails with ERROR_LINE, the second succeeds
  local d="$tmp/$1"; mkdir -p "$d/root/scripts/cmux-next" "$d/bin" "$d/work" "$d/root/cmux-next-ios/CmuxMobileKit"
  cp "$here/../../cmux-next/stale-pcm-retry-needed.sh" "$d/root/scripts/cmux-next/"
  printf '#!/bin/sh\necho "$1" >> "%s/cleared"\n' "$d" > "$d/root/scripts/cmux-next/clear-stale-scheme-build-state.sh"
  printf '#!/bin/sh\nif [ ! -f "%s/once" ]; then touch "%s/once"; echo "%s"; exit 65; fi\necho "** TEST SUCCEEDED **"\n' \
    "$d" "$d" "$2" > "$d/bin/xcodebuild"
  chmod +x "$d/bin/xcodebuild" "$d/root/scripts/cmux-next/clear-stale-scheme-build-state.sh"
  mkdir -p "$d/work/kit.xcresult"
  (cd "$d/root" && PATH="$d/bin:$PATH" root="$d/root" work="$d/work" dd_root="$d/dd" summary="$d/summary" test_udid=U bash -c "
    set -euo pipefail; note() { printf '%s\n' \"\$*\" >> \"\$summary\"; }; kit_env=(); kit_only=(-only-testing:X/Y)
    $fn
    kit_xcodebuild_test")
}

s=0; run stale "error: file '/x/CmuxMobileLinkFFIFFI.h' has been modified since the module file '/x/M.pcm' was built" || s=$?
[[ $s -eq 0 ]] || { echo "FAIL: stale module: exit $s after the second run"; exit 1; }
grep -qx "$tmp/stale/dd/dd-test" "$tmp/stale/cleared" || { echo "FAIL: stale module: dd-test not cleared"; exit 1; }
[[ ! -e "$tmp/stale/work/kit.xcresult" ]] || { echo "FAIL: stale module: the first run's result bundle was kept (xcodebuild refuses an existing one)"; exit 1; }
grep -q "SUCCEEDED" "$tmp/stale/work/test.log" || { echo "FAIL: stale module: the log is not the second run's"; exit 1; }
grep -q "cleared, tested again" "$tmp/stale/summary" || { echo "FAIL: stale module: the summary does not say so"; exit 1; }

s=0; run other "error: cannot find 'Foo' in scope" || s=$?
[[ $s -eq 65 ]] || { echo "FAIL: other error: exit $s, want 65 (no second run)"; exit 1; }
[[ ! -e "$tmp/other/cleared" ]] || { echo "FAIL: other error: dd-test was cleared"; exit 1; }
echo "PASS ios-sim-kit-test-stale-pcm"
