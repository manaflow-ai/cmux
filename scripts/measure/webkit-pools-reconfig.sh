#!/usr/bin/env bash
# Main-thread cost of one display reconfiguration per WKProcessPool (hang-watch c357038328, cmuxterm-hq#46286).
# Builds scripts/measure/webkit-pools-reconfig.m and runs it in the console user's GUI session with 0, 1, 2 and 4
# pools, arms interleaved over `sets` passes, each pass adding/removing a virtual display `rounds` times.
#   cmux-ci run --class light --label measure --display --script scripts/measure/webkit-pools-reconfig.sh --ref <sha> \
#     [--arg=rounds=5] [--arg=sets=3] [--arg=pools=0,1,2,4]
# Prints the probe's "POOLS-RECONFIG pools=P ..." line per arm and pass.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
rounds=5 sets=3 arms="0,1,2,4"
for a in "$@"; do case "$a" in rounds=*) rounds="${a#rounds=}";; sets=*) sets="${a#sets=}";; pools=*) arms="${a#pools=}";; esac; done
out="$(pwd)/artifacts/webkit-pools-reconfig"
mkdir -p "$out"
xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework WebKit \
  scripts/measure/webkit-pools-reconfig.m -o "$out/WebKitPoolsReconfig"
codesign -s - --force "$out/WebKitPoolsReconfig" 2>/dev/null || true
echo "host $(hostname -s) macOS $(sw_vers -productVersion) $(sysctl -n machdep.cpu.brand_string)"
for s in $(seq 1 "$sets"); do
  for p in ${arms//,/ }; do
    log="$out/pools-$p-set-$s.log"
    GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh "$out/WebKitPoolsReconfig" "$p" "$rounds" > "$log" 2>&1 || true
    grep -E '^(change|POOLS-RECONFIG)' "$log" | sed "s/^/set=$s /" || { echo "set=$s pools=$p no result:"; tail -5 "$log"; }
  done
done
