#!/usr/bin/env bash
# What a chat feels like in the cmux NEXT NIGHTLY already running on this fleet Mac (goal chats-flat-at-any-length):
# which of the felt numbers a Release NIGHTLY can answer at all, and the ones it can, read from the app itself.
# Leo, 2026-11-29: "honestly how about we either go further on the goal or find more goals and better goals? without
# trying to reward hack, of course" and "ya ok i'd like us to aim for smooth 120hz tbh".
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/chats-felt-nightly.sh \
#     --ref <sha> --artifact artifacts/chats-felt-nightly/report.json [--arg=--seconds=20] [--arg=--cpu-load]
#     [--arg=--vdisplay=120]
#
# It launches, relaunches, quits and kills nothing of the app, and touches no window: a NIGHTLY that is not running
# is reported as such. It reads:
#   1. the host: model, macOS, every display's refresh rate (system_profiler SPDisplaysDataType; a ProMotion panel
#      reads "ProMotion" there, a 120 Hz one "@ 120.00Hz"), the console user.
#   2. the NIGHTLY bundle: version, CMUXCommit, the GUI's pid.
#   3. the control socket (~/.local/state/cmux-next/cmux-nightly.sock, then the old /tmp path): whether the bench
#      reads answer on it. debug.frames {action: read}, debug.key {dry_run: true} and debug.hangs are read-only
#      asks; a Release router drops every debug.* method (ControlRouter.debugMethodsAllowed, and
#      scripts/cmux-next/check-no-bench-hooks.sh keeps CMUX_BENCH_HOOKS out of a shipped app), so the expected
#      answer is "unknown method". perf.probes.enable {} reads the Release probe gate's state.
#   4. --seconds (default 20) of the Release frame probe: perf.probes.enable {on: true, ttl_s: seconds + 60}, then
#      perf.frames start / read / stop, then perf.probes.enable {on: false}. perf.frames is DebugFrameProbe: the
#      intervals between CADisplayLink callbacks (FrameScheduler: window/screen displayLink), not a self-timed
#      loop; its `missed` counts intervals over 1.5 refresh periods and `missed_split` says whose (main_late,
#      commit_late, presented_late). Each interval is between two ticks' display-link `timestamp`s (the vsync time of
#      the frame the link fired for, so intervals are whole refreshes): a vsync the main thread did not serve shows as
#      a long interval; a frame Chromium or Ghostty drew late in its own process does not. Without --drive-scroll nothing drives a scroll, a stream or a keystroke: this is the app's idle
#      frame pacing (under --cpu-load, under load), never a scroll number.
#      perf.input_latency (PerfInputLatencyProbe) records over the same window: every real key anyone types, its
#      event time (NSEvent.timestamp) to the end of the main-thread turn that handled it (dispatch_*) and to the
#      display time (CADisplayLink targetTimestamp) of the first frame after that turn (frame_*). Nothing types here;
#      with no keys it reads keys: 0. A Release NIGHTLY older than that recorder answers it with an error.
#   4b. --drive-scroll only (it scrolls the key window, so it is opt-in): perf.frames start, then
#      perf.drive.scroll {action: start, px_per_s: -/+3000, seconds: S/2 each way} (PerfScrollDriver, a measurement
#      driver: in-process continuous scroll-wheel events through the window's sendEvent, no CGEvent posting or grant),
#      then perf.frames read: the frame intervals of a real scroll of whatever is under the window's center.
#   5. the unified log's Release chat-open lines for the last hour (AgentPaneOpenTiming, `painted ms=N`): the open
#      times of real opens on this Mac, if anyone opened a chat.
# --vdisplay=HZ (opt-in) measures at HZ on a fleet Mac whose own panel is 60 Hz. Leo, 2026-11-29, on "fleet has no
# 120 Hz Mac,": "just give it a virtual screen tho?" It builds scripts/ci/frame-pacing/vdisplay.m and runs
# `VDisplay HZ HOLD mirror`: a virtual display at HZ, with every other display mirroring it for the helper's life only
# (kCGConfigureForAppOnly), so the running NIGHTLY's windows sit on it and its display link ticks at HZ. The helper
# is stopped by its PID when the read ends and the old arrangement comes back with it. facts.vdisplay holds its
# ready line (measured interval) or why there was none; without a ready line the read runs on the real display.
# --cpu-load runs hw.ncpu / 4 + 1 spinners of 4 threads (scripts/measure/qos-load-bench/spin.c, as split-spring.sh)
# through the frame read, stopped by PID after it.
# Writes artifacts/chats-felt-nightly/report.json (chats-felt-nightly/v1): facts, the answers, the frame read, the
# open times, and `bounds`: each felt bound with its reading, or `unreadable` and what would have to ship for a
# Release NIGHTLY to answer it. Exit 0 with a report, 2 on bad arguments.
set -uo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" || exit 3
seconds=20 cpu_load=0 drive_scroll=0 fleet=0 vdisplay_hz=""
for arg in "$@"; do
  case "$arg" in
    --seconds=*) seconds="${arg#--seconds=}" ;;
    --cpu-load) cpu_load=1 ;;
    --drive-scroll) drive_scroll=1 ;;
    --fleet) fleet=1 ;;
    --vdisplay=*) vdisplay_hz="${arg#--vdisplay=}" ;;
    *) echo "chats-felt-nightly: unknown argument: $arg" >&2; exit 2 ;;
  esac
done
case "$seconds" in ''|*[!0-9]*) echo "chats-felt-nightly: --seconds takes whole seconds" >&2; exit 2 ;; esac
if [ "$seconds" -lt 1 ] || [ "$seconds" -gt 300 ]; then echo "chats-felt-nightly: --seconds is 1..300" >&2; exit 2; fi
# --fleet (opt-in; scripts/measure/chats-felt-fleet.py): on a fleet Mac only, launch a fresh-home copy of the installed
# NIGHTLY on a scratch acpmux with 1k/100k/1M-row chats and read each. Refused (exit 4) anywhere else, before any load.
if [ "$fleet" = 1 ]; then
  python3 -I scripts/measure/chats-felt-fleet.py --check || exit 4
fi
case "$vdisplay_hz" in ''|[1-9][0-9]|[1-9][0-9][0-9]) ;; *) echo "chats-felt-nightly: --vdisplay takes a refresh rate in Hz" >&2; exit 2 ;; esac
out="$(pwd)/artifacts/chats-felt-nightly"
mkdir -p "$out"
scratch="$(mktemp -d)"
spin_pids="" vdisplay_pid=""
cleanup() {
  if [ -n "$vdisplay_pid" ]; then
    kill "$vdisplay_pid" 2>/dev/null || true  # the helper this script started, by its PID
    wait "$vdisplay_pid" 2>/dev/null || true  # the display arrangement is back once it has exited
    vdisplay_pid=""
  fi
  for pid in $spin_pids; do kill "$pid" 2>/dev/null || true; done  # only the spinners this script started
  for pid in $spin_pids; do wait "$pid" 2>/dev/null || true; done
  spin_pids=""
  rm -rf "$scratch"
}
trap cleanup EXIT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 130' INT

app=""
for a in "/Applications/cmux NIGHTLY.app" "$HOME/Applications/cmux NIGHTLY.app"; do
  if [ -f "$a/Contents/Info.plist" ]; then app="$a"; break; fi
done
vdisplay_line=""
if [ -n "$vdisplay_hz" ]; then
  vd="$scratch/VDisplay.app/Contents/MacOS"
  mkdir -p "$vd"
  if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
      scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay" 2>"$scratch/vdisplay-clang.err"; then
    cp scripts/ci/frame-pacing/VDisplay-Info.plist "$scratch/VDisplay.app/Contents/Info.plist"
    codesign -s - --force "$scratch/VDisplay.app" 2>/dev/null || true
    "$vd/VDisplay" "$vdisplay_hz" $((seconds * 2 + 180)) mirror 1920x1200 >"$scratch/vdisplay.out" 2>"$scratch/vdisplay.err" &
    vdisplay_pid=$!
    for _ in $(seq 60); do
      grep -q '^ready\|^error' "$scratch/vdisplay.out" 2>/dev/null && break
      kill -0 "$vdisplay_pid" 2>/dev/null || break
      sleep 0.5
    done
    vdisplay_line="$(grep -m1 '^ready\|^error' "$scratch/vdisplay.out" 2>/dev/null || true)"
    [ -n "$vdisplay_line" ] || vdisplay_line="error: no ready line ($(head -c 300 "$scratch/vdisplay.err" 2>/dev/null | tr '\n' ' '))"
    case "$vdisplay_line" in ready*) sleep 2 ;; esac  # the NIGHTLY's windows settle on the mirrored display
  else
    vdisplay_line="error: vdisplay.m did not compile ($(head -c 300 "$scratch/vdisplay-clang.err" | tr '\n' ' '))"
  fi
  echo "chats-felt-nightly: VDISPLAY ${vdisplay_hz} Hz: $vdisplay_line"
fi
system_profiler -json SPDisplaysDataType >"$scratch/displays.json" 2>/dev/null || echo '{}' >"$scratch/displays.json"
ps -axo pid=,user=,command= | grep -F 'cmux NIGHTLY.app/Contents/MacOS/' | grep -v -e grep -e Helper -e helper \
  >"$scratch/gui.txt" 2>/dev/null || true
/usr/bin/log show --last 1h --style compact \
  --predicate 'subsystem == "com.cmuxterm.app.next" AND category == "chat-open"' >"$scratch/chat-open.log" 2>/dev/null || true

cpu_json=null
if [ "$cpu_load" = 1 ]; then
  ncpu="$(sysctl -n hw.ncpu)"
  spinners=$((ncpu / 4 + 1))
  if cc -O2 -o "$scratch/spin" scripts/measure/qos-load-bench/spin.c 2>"$scratch/spin.err"; then
    i=0
    while [ "$i" -lt "$spinners" ]; do "$scratch/spin" & spin_pids="$spin_pids $!"; i=$((i + 1)); done
    cpu_json="{\"spinners\": $spinners, \"threads\": $((spinners * 4)), \"ncpu\": $ncpu}"
    echo "chats-felt-nightly: CPU-LOAD $spinners spinners on $ncpu cores"
    sleep 2  # the spinners on their cores before the frame read
  else
    cpu_json="{\"error\": \"spin.c did not compile\"}"
  fi
fi

if [ "$fleet" = 1 ]; then
  fargs=("--seconds=$seconds" "--cpu-json=$cpu_json")
  [ "$drive_scroll" = 1 ] && fargs+=("--drive-scroll")
  [ -n "${CHATS_FELT_SIZES:-}" ] && fargs+=("--sizes=$CHATS_FELT_SIZES")
  [ -n "$vdisplay_line" ] && fargs+=("--vdisplay-line=$vdisplay_line")
  scripts/ci/frame-pacing/console-session.sh python3 -I scripts/measure/chats-felt-fleet.py "$out/report.json" "${fargs[@]}"
  status=$?
  cleanup
  echo "chats-felt-nightly: fleet report at artifacts/chats-felt-nightly/report.json (exit $status)"
  exit "$status"
fi

python3 -I - "$out/report.json" "$app" "$seconds" "$scratch" "$cpu_json" "$drive_scroll" "$vdisplay_hz" "$vdisplay_line" <<'PY'
import json, os, plistlib, re, socket, subprocess, sys, time

report_path, app, seconds, scratch, cpu_json = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
drive_scroll = sys.argv[6] == "1"
vdisplay_hz, vdisplay_line = sys.argv[7], sys.argv[8]
home = os.path.expanduser("~")


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout.strip()
    except Exception:
        return ""


facts = {"host": run("hostname", "-s"), "user": run("id", "-un"), "model": run("sysctl", "-n", "hw.model"),
         "chip": run("sysctl", "-n", "machdep.cpu.brand_string"), "macos": run("sw_vers", "-productVersion"),
         "load": run("sysctl", "-n", "vm.loadavg")}
console = run("stat", "-f", "%Su", "/dev/console")
facts["console_user"] = console or None
if vdisplay_hz:
    m = re.match(r"ready (\d+) ([\d.]+)", vdisplay_line)
    facts["vdisplay"] = {"requested_hz": float(vdisplay_hz), "ok": bool(m), "display": int(m.group(1)) if m else None,
                         "refresh_ms": float(m.group(2)) if m else None, "line": vdisplay_line}

displays = []
try:
    for gpu in json.load(open(os.path.join(scratch, "displays.json"))).get("SPDisplaysDataType") or []:
        for d in gpu.get("spdisplays_ndrvs") or []:
            res = str(d.get("_spdisplays_resolution") or d.get("spdisplays_resolution") or "")
            m = re.search(r"@\s*([\d.]+)\s*Hz", res)
            text = json.dumps(d)
            displays.append({"name": d.get("_name"), "resolution": res, "hz": float(m.group(1)) if m else None,
                             "promotion": "promotion" in text.lower(), "main": d.get("spdisplays_main") == "spdisplays_yes"})
except Exception as e:  # a host with no display answer still gets a report
    displays.append({"error": str(e)[:200]})
facts["displays"] = displays
facts["any_120hz"] = any((d.get("hz") or 0) >= 119 or d.get("promotion") for d in displays) \
    or ((facts.get("vdisplay") or {}).get("refresh_ms") or 99) <= 8.4  # --vdisplay's display: system_profiler never lists it

nightly = {"app": app or None}
if app:
    try:
        info = plistlib.load(open(os.path.join(app, "Contents", "Info.plist"), "rb"))
        nightly.update(version=info.get("CFBundleShortVersionString"), build=info.get("CFBundleVersion"),
                       commit=info.get("CMUXCommit"), bundle_id=info.get("CFBundleIdentifier"))
    except Exception as e:
        nightly["plist_error"] = str(e)[:200]
gui = [line.split(None, 2) for line in open(os.path.join(scratch, "gui.txt")).read().splitlines() if line.strip()]
nightly["gui"] = [{"pid": int(g[0]), "user": g[1]} for g in gui if len(g) >= 2 and g[0].isdigit()]

candidates = [os.path.join(home, ".local/state/cmux-next/cmux-nightly.sock"), "/tmp/cmux-nightly.sock"]
sock_path = next((p for p in candidates if os.path.exists(p)), None)
nightly["socket"] = sock_path
next_id = [0]


def call(method, params=None, timeout=10.0):
    """One request on the NIGHTLY's control socket (newline-delimited JSON): {ok, result|error, ms}."""
    if not sock_path:
        return {"ok": False, "error": "no socket"}
    next_id[0] += 1
    t0 = time.monotonic()
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(timeout)
            s.connect(sock_path)
            s.sendall((json.dumps({"id": next_id[0], "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = s.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
    except Exception as e:
        return {"ok": False, "error": f"{type(e).__name__}: {e}"[:300], "ms": round((time.monotonic() - t0) * 1000, 1)}
    ms = round((time.monotonic() - t0) * 1000, 1)
    if "error" in reply and reply["error"]:
        return {"ok": False, "error": reply["error"], "ms": ms}
    return {"ok": True, "result": reply.get("result"), "ms": ms}


def short(answer):
    a = dict(answer)
    if a.get("ok"):
        a["result"] = json.dumps(a.get("result"))[:400]
    return a


answers = {}
if sock_path:
    answers["snapshot.get"] = {k: v for k, v in call("snapshot.get").items() if k != "result"}
    answers["debug.frames"] = short(call("debug.frames", {"action": "read"}))
    answers["debug.key"] = short(call("debug.key", {"dry_run": True}))
    answers["debug.hangs"] = short(call("debug.hangs"))
    answers["perf.probes.enable(read)"] = short(call("perf.probes.enable"))
debug_answers = any(answers.get(m, {}).get("ok") for m in ("debug.frames", "debug.key", "debug.hangs"))

frames = None
input_latency = None
scroll = None
if sock_path and answers.get("perf.probes.enable(read)", {}).get("ok"):
    on = call("perf.probes.enable", {"on": True, "ttl_s": seconds + 60})
    hangs0 = call("perf.hangs")
    start = call("perf.frames", {"action": "start"})
    keys_start = call("perf.input_latency", {"action": "start"})
    time.sleep(seconds)
    read = call("perf.frames", {"action": "read", "raw": True})
    stop = call("perf.frames", {"action": "stop"})
    keys = call("perf.input_latency", {"action": "stop"})
    input_latency = {"start": short(keys_start), "read": keys.get("result") if keys.get("ok") else None,
                     "error": None if keys.get("ok") else keys.get("error")}
    if drive_scroll:
        half = max(1, seconds // 2)
        scroll = {"seconds_each_way": half, "px_per_s": 3000, "runs": []}
        for speed in (3000, -3000):  # toward the top, then back toward the end
            call("perf.frames", {"action": "start"})
            drive = call("perf.drive.scroll", {"action": "start", "px_per_s": speed, "seconds": half})
            time.sleep(half + 0.5)
            fr = call("perf.frames", {"action": "stop", "raw": True})
            after = call("perf.drive.scroll", {"action": "read"})
            fr_r = fr.get("result") if fr.get("ok") else None
            iv = (fr_r or {}).get("intervals_ms") or []
            scroll["runs"].append({
                "px_per_s": speed, "drive_start": short(drive), "drive": after.get("result") if after.get("ok") else after.get("error"),
                "frames": {k: v for k, v in (fr_r or {}).items() if k not in ("intervals_ms", "main_ms")} or fr.get("error"),
                "over_8_33_ms": sum(1 for x in iv if x > 1000 / 120)})
    hangs1 = call("perf.hangs")
    off = call("perf.probes.enable", {"on": False})
    frames = {"seconds": seconds, "enable": short(on), "start": short(start), "stop_ok": stop.get("ok"),
              "off_ok": off.get("ok"), "hangs_before": hangs0.get("result"), "hangs_after": hangs1.get("result")}
    r = read.get("result") if read.get("ok") else None
    if isinstance(r, dict):
        frames["read"] = {k: v for k, v in r.items() if k not in ("intervals_ms", "main_ms")}
        iv = r.get("intervals_ms") or []
        frames["intervals_n"] = len(iv)
        frames["over_8_33_ms"] = sum(1 for x in iv if x > 1000 / 120)
    else:
        frames["read_error"] = read.get("error")

opens = [int(m.group(1)) for m in re.finditer(r"painted ms=(\d+)", open(os.path.join(scratch, "chat-open.log"), errors="replace").read())]
not_loaded = open(os.path.join(scratch, "chat-open.log"), errors="replace").read().count("not loaded in")


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))] if xs else None


read = (frames or {}).get("read") or {}
refresh = read.get("refresh_ms")
bounds = {
    "frame_p99_ms<=8.33 (idle pacing, not scroll)": {
        "reading": read.get("p99_ms"), "refresh_ms": refresh, "missed": read.get("missed"),
        "met": (read.get("p99_ms") is not None and read["p99_ms"] <= 1000 / 120 and refresh is not None and refresh <= 8.4
                and read.get("missed") == 0),
        "note": "CADisplayLink callback intervals with nothing driven; refresh_ms > 8.4 means the display is not 120 Hz"},
    "scroll_frame_p99<=8.33ms, 0 dropped (100k, 1M rows)": {
        "reading": [{"px_per_s": r["px_per_s"], "p99_ms": (r["frames"] or {}).get("p99_ms") if isinstance(r["frames"], dict) else None,
                     "missed": (r["frames"] or {}).get("missed") if isinstance(r["frames"], dict) else None,
                     "over_8_33_ms": r["over_8_33_ms"]} for r in (scroll or {}).get("runs", [])] or None,
        "note": "--drive-scroll drives perf.drive.scroll over whatever the key window shows at its center; which chat "
        "and how many rows it holds is not set here: a 100k/1M-row run still needs a chat-sim fixture import into the "
        "NIGHTLY's acpmux" if scroll else "run with --drive-scroll (perf.drive.scroll); 100k/1M rows still need a fixture"},
    "key_to_glyph_p99<50ms": {
        "reading": {k: ((input_latency or {}).get("read") or {}).get(k) for k in ("keys", "dispatch_p99_ms", "frame_p50_ms", "frame_p99_ms", "frame_max_ms", "frame_over_50_ms")},
        "met": None if not ((input_latency or {}).get("read") or {}).get("keys") else input_latency["read"]["frame_p99_ms"] < 50,
        "note": "perf.input_latency: real keys only (nothing types here), event time to the first frame after the main "
        "thread handled the key: a floor for a surface drawn out of process (chat page, terminal); the chat composer's "
        "own key-to-paint is agent.chat.perf's typing"},
    "open_warm<200ms / cold<500ms": {
        "reading": {"opens": len(opens), "p50_ms": pct(opens, 50), "p99_ms": pct(opens, 99), "not_loaded": not_loaded},
        "note": "Release chat-open log lines from the last hour (AgentPaneOpenTiming); warm/cold is not split there, "
        "and nothing here opens a chat"},
    "jump_to_bottom<100ms": {"reading": None, "unreadable": "this mode drives no chat; --fleet reads it per size "
                             "(perf.drive.jump End presses timed by agent.chat.perf's jump.to_visible)"},
}
report = {"schema": "chats-felt-nightly/v1", "facts": facts, "nightly": nightly, "answers": answers,
          "debug_methods_answer": debug_answers, "frames": frames, "input_latency": input_latency, "scroll": scroll, "cpu_load": json.loads(cpu_json), "bounds": bounds}
with open(report_path, "w") as f:
    json.dump(report, f, indent=1)
print(json.dumps({"host": facts["host"], "model": facts["model"], "vdisplay": facts.get("vdisplay"), "displays": [(d.get("name"), d.get("hz"), d.get("promotion")) for d in displays],
                  "nightly": {k: nightly.get(k) for k in ("build", "commit", "socket")}, "gui": nightly["gui"],
                  "debug_methods_answer": debug_answers,
                  "answers": {k: (v.get("ok"), str(v.get("error"))[:120]) for k, v in answers.items()},
                  "frames": {k: read.get(k) for k in ("frames", "refresh_ms", "p50_ms", "p95_ms", "p99_ms", "max_ms", "missed")},
                  "opens": len(opens)}, indent=1))
# A run that read no frame interval is not a reading (exit 5; the report is still written). 2026-11-30: this probe
# exited 0 on zero frames and looked green.
if not (frames or {}).get("intervals_n"):
    why = "the NIGHTLY's debug socket did not answer perf.probes.enable" if frames is None else \
        f"perf.frames read no intervals ({(frames or {}).get('read_error') or 'empty read'})"
    print(f"chats-felt-nightly: no reading: {why}", file=sys.stderr)
    sys.exit(5)
PY
status=$?
for pid in $spin_pids; do kill "$pid" 2>/dev/null || true; done
echo "chats-felt-nightly: report at artifacts/chats-felt-nightly/report.json (exit $status)"
exit "$status"
