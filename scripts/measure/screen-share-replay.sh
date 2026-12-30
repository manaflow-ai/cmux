#!/usr/bin/env bash
# The screen-share viewer's Decode + Present, read in a published cmux NEXT NIGHTLY with no host peer: a recorded
# share (a display recording of a moving window, or a movie you name) is replayed through a Screen Sharing tab's
# own decoder and presenter (`cmux app mac-screen-replay`, cmux#64138), and the pane's decode_present_ms is the
# number. Goal screen-share-viewer-present (hq goals/screen-share-viewer-present.md): NOW's
# screen_share_fast.viewer_decode_present_p50_ms, read from a replay run when no pair run has it.
#   cmux-ci run --class exclusive --label measure --display --script scripts/measure/screen-share-replay.sh \
#     --ref <sha> [--arg=build=VERSION | --arg=dmg=URL] [--arg=movie=PATH] [--arg=seconds=8] [--arg=frames=120] \
#     --artifact .build/screen-share-replay/report.tgz --timeout 1800
#   build=VERSION  a NIGHTLY's build number: its DMG on files-next.cmux.com (default: the newest in the NEXT feed)
#   dmg=URL        any NIGHTLY DMG
#   movie=PATH     replay this H.264 or HEVC movie (on the worker) instead of recording one
#   seconds=N      the recording's length (default 8)
#   frames=N       frames to wait for on the glass (1-120, default 120)
#   vdisplay=HZ    put a virtual main display at HZ (1920 x 1200) under the run, the way burst-bench.sh --vdisplay does:
#                  a Mac whose own display macOS does not draw to (a dummy plug, a headless mini) gives every frame a
#                  present time of 0, so decode_present_ms stays empty; a virtual display always counts as on screen
# The app is a side instance (scripts/cmux-next/side-instance.sh: its own bundle id and data; the Mac's own apps
# are untouched). Without movie=, scripts/measure/screen-share-replay-motion.swift animates a window while
# CuaDriver (the fleet's granted recorder) records the display; `cmux tab new-mac-screen` opens the viewer tab
# and `cmux app mac-screen-replay --tab T --path REC --frames N --json` plays it.
# Prints SSR lines and `SSR RESULT {json}` (the replay report plus host, app, commit); report.tgz holds replay.json
# and the recording. Exit 0 when frames reached the glass, 1 when the replay did not present, 3 the rig could not
# run it (no download, no CuaDriver, no app socket).
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/screen-share-replay"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" movie="" seconds=8 frames=120 vdisplay_hz=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    movie=/*) movie="${arg#movie=}" ;;
    seconds=*) seconds="${arg#seconds=}" ;;
    frames=*) frames="${arg#frames=}" ;;
    vdisplay=*) vdisplay_hz="${arg#vdisplay=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$seconds" =~ ^[0-9]+$ && "$seconds" -ge 2 && "$seconds" -le 60 ]] || { echo "seconds=N takes 2-60" >&2; exit 2; }
[[ "$frames" =~ ^[0-9]+$ && "$frames" -ge 1 && "$frames" -le 120 ]] || { echo "frames=N takes 1-120" >&2; exit 2; }
[[ -z "$vdisplay_hz" || "$vdisplay_hz" =~ ^[0-9]+$ && "$vdisplay_hz" -ge 24 && "$vdisplay_hz" -le 240 ]] || { echo "vdisplay=HZ takes 24-240" >&2; exit 2; }
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
host="$(scutil --get ComputerName 2>/dev/null || hostname -s)"
echo "SSR host $host macOS $(sw_vers -productVersion) session $(launchctl managername) dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/screen-share-replay.XXXXXX")"
mkdir -p "$work/side" "$work/app"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="ssreplay"
mnt="" motion_pid="" vdisplay_pid="" vd="" awake_pid=""
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  [[ -n "$motion_pid" ]] && kill "$motion_pid" 2>/dev/null
  [[ -n "$awake_pid" ]] && kill "$awake_pid" 2>/dev/null
  # the helper this script started: `open` made it, so it is found by its own app path under this run's folder
  if [[ -n "$vdisplay_pid" ]]; then pkill -f "$vd/VDisplay.app/" 2>/dev/null || true; fi
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Hold the display awake for the whole run (hq docs/handbook/gui-probe-idles-until-the-display-sleeps.md): an idle
# console's display sleep takes every window off screen, macOS then gives the layer no present time and every
# frame counts as unpresented (decode fine, frames_presented 0: cmux31, cmux33, austin-mini-0, 2026-11-29). -u also
# wakes a display that was already asleep. It ends with this script (-w) and in cleanup.
caffeinate -d -i -u -w $$ >/dev/null 2>&1 &
awake_pid=$!

# vdisplay=HZ: the same helper burst-bench.sh runs (scripts/ci/frame-pacing/vdisplay.m), made the main display so the
# motion window, the recording and the viewer tab all land on it.
if [[ -n "$vdisplay_hz" ]]; then
  vd="$out/vdisplay"
  mkdir -p "$vd/VDisplay.app/Contents/MacOS"
  if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
      scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay.app/Contents/MacOS/VDisplay" 2> "$vd/clang.err"; then
    cp scripts/ci/frame-pacing/VDisplay-Info.plist "$vd/VDisplay.app/Contents/Info.plist"
    codesign -s - --force "$vd/VDisplay.app" 2>/dev/null || true
    # Through LaunchServices, as burst-bench.sh does: run straight from the step's shell the helper made the display
    # main but AppKit never listed it (visible=0x0 drawn=0.00) and no frame got a present time (cmux33, cmux-austin-mini-0,
    # 2026-11-29).
    : > "$vd/out"; : > "$vd/err"
    open --stdout "$vd/out" --stderr "$vd/err" "$vd/VDisplay.app" --args "$vdisplay_hz" 3600 main 1920x1200
    vdisplay_pid=1
    for _ in $(seq 20); do
      grep -q '^ready\|^error' "$vd/out" 2>/dev/null && break
      sleep 1  # bounded wait for the helper's own ready line
    done
    echo "SSR vdisplay: $(grep -m1 '^ready\|^error' "$vd/out" 2>/dev/null || echo 'the virtual display never reported')"
    echo "SSR vdisplay out: $(tr '\n' ';' < "$vd/out" | head -c 500) err: $(tr '\n' ';' < "$vd/err" | head -c 500)"
    vd_id="$(sed -n 's/^ready \([0-9]*\) [0-9.]* main=\1 .*/\1/p' "$vd/out" 2>/dev/null | head -1 || true)"
    if [[ -n "$vd_id" ]]; then
      vd_main="" vd_deadline=$((SECONDS + 15))
      while (( SECONDS < vd_deadline )); do
        vd_main="$("$vd/VDisplay.app/Contents/MacOS/VDisplay" probe 2>/dev/null | awk '$1 == "main" {print $2}' || true)"
        [[ "$vd_main" == "$vd_id" ]] && break
        sleep 0.2
      done
      [[ "$vd_main" == "$vd_id" ]] || echo "SSR vdisplay: a new process still sees display ${vd_main:-?} as main, not the virtual display $vd_id, after 15 s"
    fi
  else
    echo "SSR vdisplay: the helper did not compile; replaying on the Mac's own display"
  fi
fi

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "SSR" || { echo "SSR download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
app="$work/app/cmux NIGHTLY.app"
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
measure_detach_dmg "$mnt" || exit 3
mnt=""
pb() { [[ -f "$app/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist" 2>/dev/null || true; }
commit="$(pb CMUXCommit)"
echo "SSR app version $(pb CFBundleShortVersionString) build $(pb CFBundleVersion) commit $commit"

# The movie first: the app is not running yet, so nothing else is on the display but the motion window.
rec="$out/recording.mp4"
if [[ -n "$movie" ]]; then
  [[ -f "$movie" ]] || { echo "SSR movie $movie not found"; exit 3; }
  cp "$movie" "$rec" || exit 3
  recording="$(basename "$movie")"
else
  xcrun swiftc -O -o "$work/motion" scripts/measure/screen-share-replay-motion.swift 2>"$out/swiftc.log" \
    || { cat "$out/swiftc.log" >&2; exit 3; }
  "$work/motion" "$((seconds + 4))" >"$work/motion.out" 2>&1 &
  motion_pid=$!
  for _ in $(seq 1 20); do grep -q READY "$work/motion.out" 2>/dev/null && break; sleep 0.5; done
  grep -q READY "$work/motion.out" || { echo "SSR the motion window did not open"; exit 3; }
  python3 scripts/measure/launch_reveal_record.py record "$work/rec" "$seconds" >"$work/rec.out" 2>&1
  rc=$?
  cat "$work/rec.out"
  [[ $rc -eq 0 ]] || { echo "SSR CANNOT record (exit $rc)"; exit 3; }
  video="$(sed -n 's/^VIDEO //p' "$work/rec.out" | tail -1)"
  [[ -f "$video" ]] || { echo "SSR no recording"; exit 3; }
  cp "$video" "$rec" || exit 3
  kill "$motion_pid" 2>/dev/null; wait "$motion_pid" 2>/dev/null; motion_pid=""
  recording="display-recording-scrolling-text-${seconds}s.mp4"
fi
echo "SSR recording $recording $(stat -f %z "$rec") bytes sha256 $(shasum -a 256 "$rec" | cut -c1-16)"

"$side" make "$name" --from "$app" --label "cmux ssr" >"$out/side.log" 2>&1 || { echo "SSR side instance make failed"; exit 3; }
eval "$("$side" cli-env "$name")"  # the copy's CLI at the copy, not the runner's acpmux
"$side" launch "$name" --shown -- --skip-onboarding >>"$out/side.log" 2>&1 || { echo "SSR side instance launch failed"; exit 3; }
sock="$("$side" socket "$name")"
for _ in $(seq 1 90); do [[ -S "$sock" ]] && break; sleep 1; done
[[ -S "$sock" ]] || { echo "SSR the app has no socket"; exit 3; }
copy="$("$side" path "$name")"
cli="$copy/Contents/Resources/bin/cmux"
run_cli() { CMUX_SOCKET_PATH="$sock" CMUX_NEXT_SOCKET_PATH="$sock" "$cli" --app-socket "$sock" "$@"; }
sleep 5  # the window settles before a tab opens
# `tab new-mac-screen` with no --device opens the Screen Sharing home page; its JSON carries `tab` only
# when the app lists the tab it opened, so a missing key is not a failure: the replay with no --tab plays
# into the home-page tab (mac_screen.replay picks one). Raw output goes in the log either way.
tab_out="$(run_cli tab new-mac-screen --json 2>"$out/tab.err")"; tab_status=$?
echo "SSR tab new-mac-screen exit=$tab_status stdout=$(printf %s "$tab_out" | head -c 400 | tr '\n' ' ') stderr=$(head -c 400 "$out/tab.err" | tr '\n' ' ')"
[[ "$tab_status" -eq 0 ]] || exit 3
tab="$(printf %s "$tab_out" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("tab") or "")
except Exception: print("")')"
tab_args=()
[[ -n "$tab" ]] && tab_args=(--tab "$tab")
echo "SSR tab ${tab:-<none: the app picks its home-page tab>}"
sleep 2  # the new tab is on screen before frames are waited for
# What a replay needs to present: the pane's window on the main display (frames of a window nobody can see
# reach the decoder but never the glass: decode_present_ms stays null, window_on_primary_display false; the first
# real Mac run, cmuxs-Mac-mini, 2026-11-29). Say what the Mac shows, and on a miss try to put the window there
# once (wake the display, bring the app and the tab forward) before the verdict.
diag() {
  echo "SSR diag console_user=$(stat -f %Su /dev/console 2>/dev/null) displays: $(system_profiler SPDisplaysDataType 2>/dev/null | grep -E 'Resolution|Display Type|Main Display|Online|Mirror|Connection' | tr -s ' ' | tr '\n' ';' | head -c 500)"
  # The first line's console_user is /dev/console's owner, the LAST GUI login (a hidden cmuxci-gui-NN account reads
  # there while the step runs in cmux's on-console session; hq docs/handbook/console-user-read-as-last-login.md).
  # Ask CoreGraphics from this step's own session instead: is it the on-console one, and which displays are active
  # and awake, which one is main, and is it a built-in/virtual one (CGDisplayIsBuiltin, vendor 0).
  echo "SSR diag cg: $(xcrun swift -e 'import CoreGraphics
import Foundation
let s = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
var n: UInt32 = 0
var ids = [CGDirectDisplayID](repeating: 0, count: 16)
CGGetActiveDisplayList(16, &ids, &n)
var d: [String] = []
for i in 0..<Int(n) { let x = ids[i]; d.append("\(x):\(CGDisplayPixelsWide(x))x\(CGDisplayPixelsHigh(x)) asleep=\(CGDisplayIsAsleep(x)) main=\(CGDisplayIsMain(x)) builtin=\(CGDisplayIsBuiltin(x)) vendor=\(CGDisplayVendorNumber(x)) online=\(CGDisplayIsOnline(x))") }
print("user=\(s["kCGSSessionUserNameKey"] ?? "?") onconsole=\(s["kCGSSessionOnConsoleKey"] ?? "?") locked=\(s["CGSSessionScreenIsLocked"] ?? "no") active=\(n) main=\(CGMainDisplayID()) [\(d.joined(separator: "; "))]")' 2>&1 | tr '\n' ' ' | head -c 700)"
  echo "SSR diag power: $(pmset -g powerstate IODisplayWrangler 2>/dev/null | tr '\n' ' ' | head -c 200) assertions: $(pmset -g assertions 2>/dev/null | grep -E 'UserIsActive|PreventUserIdleDisplaySleep' | tr -s ' ' | tr '\n' ';' | head -c 200)"
  # Is the display one macOS draws to: the wrangler's power state, the console session's flags, and whether
  # the display is a virtual or dummy one (no connection type, no vendor), which present no frames.
  echo "SSR diag display2: wrangler=$(ioreg -r -n IODisplayWrangler 2>/dev/null | grep -E 'CurrentPowerState|DevicePowerState|IOPowerManagement' | tr -s ' ' | tr '\n' ';' | head -c 200) console=$(ioreg -n Root -d1 2>/dev/null | grep -E 'kCGSSessionOnConsoleKey|CGSSessionScreenIsLocked|IOConsoleLocked' | tr -s ' ' | tr '\n' ';' | head -c 200) sp=$(system_profiler SPDisplaysDataType -json 2>/dev/null | python3 -c 'import json,sys
try:
    gpus=json.load(sys.stdin).get("SPDisplaysDataType", [])
    print(json.dumps([{k: v for k, v in d.items() if k.startswith("spdisplays_") or k in ("_name",)} for g in gpus for d in g.get("spdisplays_ndrvs", [])], separators=(",", ":"))[:500])
except Exception as e:
    print("unreadable %r" % (e,))')"
  # Why a window with a window id still gets no present time from macOS: the session is locked or on the screen
  # saver, another app is in front, or AppKit says the window is occluded (debug.window_list `occluded`).
  echo "SSR diag session: locked=$(ioreg -n Root -d1 -a 2>/dev/null | grep -A1 CGSSessionScreenIsLocked | tr -d ' \t\n' | head -c 80) screensaver=$(pgrep -x ScreenSaverEngine >/dev/null 2>&1 && echo yes || echo no) front=$(lsappinfo info -only name "$(lsappinfo front 2>/dev/null)" 2>/dev/null | head -c 80)"
  # The app socket speaks line-delimited JSON (the `cmux` CLI has no `rpc` verb), so ask it directly.
  echo "SSR diag windows: $(python3 - "$sock" <<'PY' 2>&1
import json, socket, sys
try:
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.settimeout(20)
    c.connect(sys.argv[1])
    c.sendall((json.dumps({"id": 1, "method": "debug.window_list", "params": {}}) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = c.recv(1 << 20)
        if not chunk:
            break
        buf += chunk
    r = json.loads(buf)
    rows = (r.get("result") or r).get("windows", [])
    print(json.dumps([{k: w.get(k) for k in ("id", "kind", "visible", "occluded", "key", "miniaturized", "alpha", "level")} for w in rows], separators=(",", ":"))[:900])
    if not rows:
        print("empty; raw reply: " + buf.decode("utf-8", "replace")[:300].replace(chr(10), " "))
except Exception as e:
    print("unreadable: %r" % (e,))
PY
)"
  run_cli app mac-screens --json 2>&1 | python3 -c 'import json,sys
t=sys.stdin.read()
try:
    rows=json.loads(t).get("tabs", [])
    print("SSR diag tabs: " + json.dumps([{k: r.get(k) for k in ("tab","state","gate","has_frame","window_id","window_on_primary_display","window_frame_points","primary_screen_frame_points","window_visible","window_occluded","window_on_active_space","window_miniaturized","window_alpha","window_level","app_active","metal_layers")} for r in rows], separators=(",", ":"))[:1500])
except Exception:
    print("SSR diag tabs unreadable: " + t[:300].replace(chr(10), " "))'
}
replay() { # replay TIMEOUT [--tab T]
  local t="$1"; shift
  run_cli app mac-screen-replay "$@" --path "$rec" --frames "$frames" --timeout "$t" --json >"$out/replay.json" 2>"$out/replay.err"
  status=$?
  echo "SSR replay exit=$status stdout=$(head -c 400 "$out/replay.json" | tr '\n' ' ') stderr=$(head -c 400 "$out/replay.err" | tr '\n' ' ')"
}
replay 30 ${tab_args[@]+"${tab_args[@]}"}
if [[ "$status" -ne 0 ]]; then
  diag
  rtab="$(python3 -c 'import json,sys
try: d=json.load(open(sys.argv[1])); print(d.get("tab") or "", d.get("store_tab") or "")
except Exception: print("")' "$out/replay.json")"
  rkey="${rtab%% *}"; rstore="${rtab#* }"
  echo "SSR no glass: retrying once after waking the display and bringing the app and tab forward (tab=$rkey store_tab=$rstore)"
  (caffeinate -u -t 5 >/dev/null 2>&1 &)
  open "$copy" 2>/dev/null
  # The first replay left the tab open but unselected: an automation open never selects it (InternalPageTabStore
  # `show`), so nothing drew its pane and it had no window (window_id null on cmuxs, cmux13s and cmux11s Macs).
  # `tab <id> focus` (tab.focus, TabHandlers.reveal) selects it in its window; it is the verb, `tab show` is not.
  pick_window_tab() {
    run_cli app mac-screens --json 2>/dev/null | python3 -c 'import json,sys
try:
    rows=json.load(sys.stdin).get("tabs", [])
    print(next((r.get("tab") for r in rows if r.get("window_id") and r.get("tab")), ""))
except Exception: print("")'
  }
  [[ -n "$rkey" ]] && echo "SSR tab focus (key): $(run_cli tab "$rkey" focus 2>&1 | head -c 300 | tr '\n' ' ')"
  [[ -n "$rstore" && "$rstore" != "$rkey" ]] && echo "SSR tab focus (store tab): $(run_cli tab "$rstore" focus 2>&1 | head -c 300 | tr '\n' ' ')"
  sleep 3
  wtab="$(pick_window_tab)"
  if [[ -z "$wtab" ]]; then
    # Still no window: open a window of its own and a fresh Screen Sharing tab in it, and focus that.
    echo "SSR windows before: $(run_cli list-windows 2>&1 | head -c 300 | tr '\n' ' ')"
    echo "SSR new-window: $(run_cli app new-window 2>&1 | head -c 300 | tr '\n' ' ')"
    sleep 3
    echo "SSR tab new-mac-screen (own window) exit: $(run_cli tab new-mac-screen --json 2>&1 | head -c 300 | tr '\n' ' ')"
    sleep 3
    [[ -n "$rkey" ]] && run_cli tab "$rkey" focus >/dev/null 2>&1
    sleep 3
    wtab="$(pick_window_tab)"
  fi
  echo "SSR tab with a window: ${wtab:-<none>}"
  if [[ -n "$wtab" ]]; then replay 60 --tab "$wtab"
  elif [[ -n "$rkey" ]]; then replay 60 --tab "$rkey"; else replay 60 ${tab_args[@]+"${tab_args[@]}"}; fi
  if [[ "$status" -ne 0 ]]; then
    diag
    echo "SSR no-glass: the replay decoded but put no frame on the glass (frames_presented 0, window_on_primary_display not true): this Mac showed the viewer no main display to present on, see the SSR diag lines"
  fi
fi
python3 - "$out/replay.json" "$host" "$commit" "$recording" "$dmg" <<'PY' || status=3
import json, sys
path, host, commit, recording, dmg = sys.argv[1:6]
report = json.load(open(path))
summary = {"host": host, "commit": commit, "recording": recording, "dmg": dmg, "report": report}
print("SSR RESULT " + json.dumps(summary, separators=(",", ":")))
dp = (report.get("decode_present_ms") or {})
print(f"SSR decode_present p50={dp.get('p50')} p95={dp.get('p95')} n={dp.get('count')} presented={report.get('frames_presented')}")
PY
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "SSR exit=$status"
exit "$status"
