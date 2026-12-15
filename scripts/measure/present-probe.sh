#!/usr/bin/env bash
# present-probe.swift on a fleet Mac: commit -> ScreenCaptureKit display time for each present path, on the
# Mac's own display and on a 120 Hz CGVirtualDisplay (scripts/ci/frame-pacing/vdisplay.m), one PRESENT_PROBE
# {json} line per path and display. Measures why the screen-share gate's Screen stage is one frame over a vsync.
#   cmux-ci run --class exclusive --measurement --display --label measure \
#     --script scripts/measure/present-probe.sh --ref <sha> [--arg=samples=60] --timeout 900
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
samples=60
for arg in "$@"; do
  case "$arg" in
    samples=[0-9]*) samples="${arg#samples=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
work=$(mktemp -d "${TMPDIR:-/tmp}/present-probe.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -O -o "$work/present-probe" scripts/measure/screen-stream-eval/present-probe.swift || exit 3
mkdir -p "$work/VDisplay.app/Contents/MacOS"
clang -fobjc-arc -framework AppKit -framework CoreVideo -framework CoreGraphics \
  scripts/ci/frame-pacing/vdisplay.m -o "$work/VDisplay.app/Contents/MacOS/VDisplay" || exit 3
sw_vers | tr '\n' ' '; sysctl -n hw.model; echo
run_paths() {  # DISPLAY_ID LABEL
  for path in appkit layer metal metal-nosync; do
    line=$(perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 120 "$work/present-probe" "$path" "$samples" "$1" 2>"$work/$2-$path.err" | tail -1)
    echo "PRESENT_PROBE {\"display_label\":\"$2\",${line#\{}"
    [[ -n "$line" ]] || tail -3 "$work/$2-$path.err"
    if [[ "$line" == *'"sck_error":'*'declined TCC'* ]]; then
      # Every later path and display would print n=0 the same way; stop instead of running to the step timeout.
      echo "present-probe: no Screen Recording grant on this host (ScreenCaptureKit declined); fleet CI steps can't" \
        "hold it. Use scripts/measure/present-time-probe.sh (Metal presentedTime, no grant) or the SIP-off" \
        "cu-driver-bench guest." >&2
      exit 4
    fi
  done
}
main_id=$("$work/VDisplay.app/Contents/MacOS/VDisplay" probe | awk '{print $2}')
echo "main display: $("$work/VDisplay.app/Contents/MacOS/VDisplay" probe)"
run_paths "$main_id" main
for hz in 120 60; do
  "$work/VDisplay.app/Contents/MacOS/VDisplay" "$hz" 600 - 1280x800 >"$work/vd-$hz.log" 2>&1 &
  vd=$!
  for _ in $(seq 1 100); do grep -q '^ready\|^error' "$work/vd-$hz.log" && break; sleep 0.2; done
  ( trap '' PIPE; echo "virtual $hz: $(head -1 "$work/vd-$hz.log")" ) || true
  vid=$(awk '/^ready/{print $2; exit}' "$work/vd-$hz.log")
  [[ -n "$vid" ]] && run_paths "$vid" "virtual$hz"
  kill "$vd" 2>/dev/null; wait "$vd" 2>/dev/null
done
