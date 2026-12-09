#!/usr/bin/env bash
# Proof that a fleet Mac runs a 120 Hz screen: bring up a 120 Hz virtual display (scripts/ci/frame-pacing/vdisplay.m,
# private CGVirtualDisplay) as main in the console user's GUI session, and print its measured refresh.
# Leo, 2026-11-29: "just give it a virtual screen tho?" / "literally any and all of hte mac fleet could take these.
# they all have vvirtual screen capacbility."
# Prints "VDISPLAY-120 host=H hz_asked=120 p50_ms=X measured_hz=Y drawn_ms=D maxfps=N verdict=PASS|FAIL".
# PASS: the display's CVDisplayLink ticks within 10% of 8.33 ms.
#   cmux-ci run --class light --label measure [--target-worker HOST] \
#     --script scripts/measure/vdisplay-120-proof.sh --ref <sha with this script> [--arg=hz=120]
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
hz=120 size=1920x1200 hold=3
for a in "$@"; do case "$a" in hz=*) hz="${a#hz=}";; size=*) size="${a#size=}";; hold=*) hold="${a#hold=}";; esac; done
out="$(pwd)/artifacts/vdisplay-120-proof"
mkdir -p "$out/VDisplay.app/Contents/MacOS"
xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
  scripts/ci/frame-pacing/vdisplay.m -o "$out/VDisplay.app/Contents/MacOS/VDisplay"
cp scripts/ci/frame-pacing/VDisplay-Info.plist "$out/VDisplay.app/Contents/Info.plist"
codesign -s - --force "$out/VDisplay.app" 2>/dev/null || true
echo "host $(hostname) macOS $(sw_vers -productVersion) $(sysctl -n machdep.cpu.brand_string)"
echo "-- physical displays before:"
system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Resolution|Refresh|Display Type|Main Display|^ {8}[A-Za-z].*:$' || true
echo "-- main display before (probe):"
GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh "$out/VDisplay.app/Contents/MacOS/VDisplay" probe 2>&1 || true
log="$out/vdisplay-$hz.log"
GITHUB_WORKSPACE="$PWD" scripts/ci/frame-pacing/console-session.sh \
  "$out/VDisplay.app/Contents/MacOS/VDisplay" "$hz" "$hold" main "$size" > "$log" 2>&1 || true
echo "-- vdisplay output:"
sed 's/^/  /' "$log" | cut -c1-400
ready="$(grep '^ready ' "$log" | tail -1 || true)"
p50="$(awk '{print $3}' < <(printf '%s\n' "$ready"))"
drawn="$(sed -n 's/.* drawn=\([0-9.]*\).*/\1/p' < <(printf '%s\n' "$ready"))"
maxfps="$(sed -n 's/.* maxfps=\([0-9]*\).*/\1/p' < <(printf '%s\n' "$ready"))"
measured="$(awk -v p="${p50:-0}" 'BEGIN{ if (p>0) printf "%.1f", 1000/p; else print 0 }')"
verdict="$(awk -v p="${p50:-0}" -v hz="$hz" 'BEGIN{ t=1000/hz; print (p>0 && p>t*0.9 && p<t*1.1) ? "PASS" : "FAIL" }')"
echo "VDISPLAY-120 host=$(hostname -s) hz_asked=$hz p50_ms=${p50:-none} measured_hz=$measured drawn_ms=${drawn:-none} maxfps=${maxfps:-none} verdict=$verdict"
[ "$verdict" = PASS ]
