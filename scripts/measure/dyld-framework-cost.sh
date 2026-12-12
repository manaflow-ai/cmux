#!/usr/bin/env bash
# What each framework cmux NEXT links eagerly costs dyld before main (goal dock-no-bounce, CMUX-631 "app bounces on
# the dock once when it opens"): on a fleet Mac, a published nightly's frameworks are dlopen'd one at a time by a
# fresh process that has already loaded AppKit (as the app has by then), runs=N times each, warm cache after a
# priming pass. Prints DFC rows: framework, median and p90 ms of its dlopen (load, fixups, initializers, the system
# libraries AppKit did not already bring). An upper bound of what moving it after finished_launching saves.
#   cmux-ci run --class shared --label measure --script scripts/measure/dyld-framework-cost.sh --ref <sha> [--arg=dmg=URL] [--arg=runs=21]
set -uo pipefail
dmg=nightly; runs=21
for a in "$@"; do case "$a" in dmg=*) dmg="${a#dmg=}";; runs=*) runs="${a#runs=}";; esac; done
source scripts/measure/remove-scratch.sh
out="$(mktemp -d)"; trap 'hdiutil detach -quiet "$out/mnt" 2>/dev/null; measure_remove_scratch "$out"' EXIT
if [[ "$dmg" == nightly ]]; then
  dmg="$(curl -fsSL --proto '=https' --retry 3 -H 'Cache-Control: no-cache' https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "DFC no nightly DMG"; exit 3; }
echo "DFC dmg $dmg"
curl -fsSL --proto '=https' --retry 3 -A cmux-dfc/1 -o "$out/a.dmg" "$dmg" || { echo "DFC download failed"; exit 3; }
mkdir "$out/mnt"; hdiutil attach -quiet -nobrowse -readonly -mountpoint "$out/mnt" "$out/a.dmg" || exit 3
app="$(ls -d "$out"/mnt/*.app | head -1)"; ditto "$app" "$out/app.app" || exit 3
fw="$out/app.app/Contents/Frameworks"
echo "DFC frameworks: $(ls "$fw" | tr '\n' ' ')"
cat > "$out/dl.c" <<'C'
#include <dlfcn.h>
#include <stdio.h>
#include <mach/mach_time.h>
int main(int c, char **v) {
  if (!dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_NOW)) return 2;
  mach_timebase_info_data_t tb; mach_timebase_info(&tb);
  uint64_t t0 = mach_absolute_time();
  for (int i = 1; i < c; i++) if (!dlopen(v[i], RTLD_NOW)) { fprintf(stderr, "%s\n", dlerror()); return 1; }
  printf("%.3f\n", (double)(mach_absolute_time() - t0) * tb.numer / tb.denom / 1e6);
  return 0;
}
C
clang -O2 -o "$out/dl" "$out/dl.c" || exit 3
targets=()
for f in WebRTC Sparkle Sentry; do [[ -e "$fw/$f.framework/$f" ]] && targets+=("$fw/$f.framework/$f"); done
ffi="$(ls "$fw"/libcmux_app_ffi*.dylib 2>/dev/null | head -1)"; [[ -n "$ffi" ]] && targets+=("$ffi")
stat() { sort -n | awk '{a[NR]=$1} END {printf "median %.2f p90 %.2f n %d", a[int((NR+1)/2)], a[int(NR*0.9+0.5)], NR}'; }
for t in "${targets[@]}" ALL3; do
  if [[ "$t" == ALL3 ]]; then set -- "$fw/WebRTC.framework/WebRTC" "$fw/Sparkle.framework/Sparkle" "$fw/Sentry.framework/Sentry"; else set -- "$t"; fi
  "$out/dl" "$@" >/dev/null || { echo "DFC $t failed"; continue; }
  vals="$(for ((i=0;i<runs;i++)); do "$out/dl" "$@"; done)"
  echo "DFC $(basename "$t") $(stat <<<"$vals")"
done
"$out/dl" >/dev/null; echo "DFC empty $(for ((i=0;i<runs;i++)); do "$out/dl"; done | stat)"
echo "DFC load $(sysctl -n vm.loadavg) host $(hostname -s)"
