#!/usr/bin/env bash
# Tests ui_build_for_testing in scripts/ci/cmux-next-ios-sim.sh with a fake xcodebuild (no Xcode):
# a stale precompiled module (exit 65, "has been modified since the module file") clears dd-ui and builds
# once more, run in the background as test ui= runs it beside the Demo build; any other failure is not retried.
# Run: bash scripts/ci/tests/ios-sim-ui-build-stale-pcm.test.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
src="$here/../cmux-next-ios-sim.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fn="$(awk '/^ui_build_for_testing\(\) \{/,/^}/' "$src")"
[[ -n "$fn" ]] || { echo "FAIL: ui_build_for_testing not found in $src"; exit 1; }
grep -q 'ui_build_for_testing "${ui_prebuild_args\[@\]}" &' "$src" || { echo "FAIL: the build beside the Demo build does not use ui_build_for_testing"; exit 1; }
[[ $(grep -v '^[[:space:]]*#' "$src" | grep -c 'xcodebuild build-for-testing') -eq 2 ]] || { echo "FAIL: a build-for-testing outside ui_build_for_testing (no stale-module retry)"; exit 1; }

run() { # CASE ERROR_LINE: the first build fails with ERROR_LINE, the second succeeds
  local d="$tmp/$1"; mkdir -p "$d/root/scripts/cmux-next" "$d/bin" "$d/work"
  cp "$here/../../cmux-next/stale-pcm-retry-needed.sh" "$d/root/scripts/cmux-next/"
  printf '#!/bin/sh\necho "$1" >> "%s/cleared"\n' "$d" > "$d/root/scripts/cmux-next/clear-stale-scheme-build-state.sh"
  printf '#!/bin/sh\nif [ ! -f "%s/once" ]; then touch "%s/once"; echo "%s"; exit 65; fi\necho "** TEST BUILD SUCCEEDED **"\n' \
    "$d" "$d" "$2" > "$d/bin/xcodebuild"
  chmod +x "$d/bin/xcodebuild" "$d/root/scripts/cmux-next/clear-stale-scheme-build-state.sh"
  PATH="$d/bin:$PATH" root="$d/root" work="$d/work" dd_root="$d/dd" summary="$d/summary" bash -c "
    set -euo pipefail; note() { printf '%s\n' \"\$*\" >> \"\$summary\"; }
    $fn
    ui_build_for_testing -scheme X & p=\$!; s=0; wait \$p || s=\$?; exit \$s"
}

s=0; run stale "error: file '/x/H.h' has been modified since the module file '/x/M.pcm' was built" || s=$?
[[ $s -eq 0 ]] || { echo "FAIL: stale module: exit $s after the second build"; exit 1; }
grep -qx "$tmp/stale/dd/dd-ui" "$tmp/stale/cleared" || { echo "FAIL: stale module: dd-ui not cleared"; exit 1; }
grep -q "SUCCEEDED" "$tmp/stale/work/ui-build.log" || { echo "FAIL: stale module: the log is not the second build's"; exit 1; }
grep -q "cleared, built again" "$tmp/stale/summary" || { echo "FAIL: stale module: the summary does not say so"; exit 1; }

s=0; run other "error: cannot find 'Foo' in scope" || s=$?
[[ $s -eq 65 ]] || { echo "FAIL: other error: exit $s, want 65 (no second build)"; exit 1; }
[[ ! -e "$tmp/other/cleared" ]] || { echo "FAIL: other error: dd-ui was cleared"; exit 1; }
echo "PASS ios-sim-ui-build-stale-pcm"
