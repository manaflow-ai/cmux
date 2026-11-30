#!/usr/bin/env bash
# Measures: cmux-next-ios INTERNAL archive wall time with Xcode's compilation cache off vs on
# (testflight-build.sh --unsigned --no-asc, CMUX_MOBILE_COMPILATION_CACHE=0/1), cold DerivedData each run
# as on CI. Runs: off, on (cold populate), on (warm) x2; prints total seconds and the "compilation cache:"
# tally/archive seconds per run. Leo 2026-11-29: "can we do faster iphone builds?"
# Fleet: `cmux-ci test --timeout 7200 -- bash scripts/measure/ios-internal-archive-cache.sh` (repo root, fleet Mac).
set -uo pipefail
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
xc=""; for a in /Applications/Xcode_27*.app; do [[ -d $a && ! $a =~ [Bb]eta|[Rr][Cc] ]] && xc=$a; done
[[ -n $xc ]] || { echo "no released Xcode 27 in /Applications"; exit 1; }
export DEVELOPER_DIR="$xc/Contents/Developer"; xcodebuild -version | head -1; hostname; sysctl -n hw.ncpu
export CMUX_CI_CPU_BUDGET=4
base=$(mktemp -d "$HOME/fib-measure.XXXX")
trap 'rm -rf "$base"' EXIT
run() { # label cache root
  local t0=$SECONDS
  CMUX_MOBILE_COMPILATION_CACHE=$2 CMUX_MOBILE_BUILDS_ROOT="$base/$3" \
    cmux-next-ios/scripts/testflight-build.sh --ref HEAD --unsigned --no-asc --marketing-version 9.9.9 --build-number 1 > "$base/$1.log" 2>&1
  local rc=$?
  echo "== $1 rc=$rc total $((SECONDS - t0)) s"; grep -E "compilation cache:|xcframework|seed" "$base/$1.log" | tail -6
  [[ $rc == 0 ]] || tail -25 "$base/$1.log"
}
run off 0 a
run on-cold 1 b
run on-warm 1 b
run on-warm2 1 b
du -sh "$base" 2>/dev/null
