#!/usr/bin/env bash
# App pane option 3 vs option 1, with Doom: the app draws into IOSurfaces the pane hands it
# (cmux-tui/crates/cmux-app-surface) against a ScreenCaptureKit capture of the app's own window. Same Doom, same
# drawing, same pane stand-in (scripts/cmux-next/app-surface/app_surface_pane.m), on a 120 Hz virtual display.
# Per path: key-sent to marker-in-pane latency (p50/p95 ms), frames/s in the pane while Doom plays its demos,
# Doom's -timedemo frames/s, CPU seconds of Doom, of the pane and of WindowServer, and peak RSS. Then a 120 frames/s
# film of both panes side by side.
#
#   cmux-ci run --class isolated --display --script scripts/measure/app-surface-doom.sh --ref <sha> \
#     --artifact artifacts/app-surface [--arg=--latency=200] [--arg=--seconds=20]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
cd "$repo"
latency=200 seconds=20 hz=120
for a in "$@"; do
  case "$a" in
    --latency=*) latency="${a#--latency=}" ;;
    --seconds=*) seconds="${a#--seconds=}" ;;
    --hz=*) hz="${a#--hz=}" ;;
    *) echo "app-surface-doom: unknown argument $a" >&2; exit 2 ;;
  esac
done
out="$repo/artifacts/app-surface"
mkdir -p "$out"
cache="${CI_SHARED_CACHE_DIR:-$HOME/Library/Caches}/app-surface-doom"

echo "app-surface-doom: unit and handoff tests (real mach ports and IOSurfaces)"
(cd cmux-tui && cargo test -q -p cmux-app-surface 2>&1 | tail -25) | tee "$out/cargo-test.log"

scripts/cmux-next/app-surface/build.sh "$cache"
bin="$cache/current/bin" wad="$cache/current/wad/freedoom1.wad"

vd_pid=""
cleanup() { [[ -n "$vd_pid" ]] && kill "$vd_pid" 2>/dev/null || true; }
trap cleanup EXIT
vd="$out/vdisplay"
mkdir -p "$vd/VDisplay.app/Contents/MacOS"
display="no virtual display"
if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
    scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay.app/Contents/MacOS/VDisplay" 2> "$vd/clang.err"; then
  cp scripts/ci/frame-pacing/VDisplay-Info.plist "$vd/VDisplay.app/Contents/Info.plist"
  codesign -s - --force "$vd/VDisplay.app" 2>/dev/null || true
  "$vd/VDisplay.app/Contents/MacOS/VDisplay" "$hz" 1800 main 1920x1200 > "$vd/out" 2> "$vd/err" &
  vd_pid=$!
  for _ in $(seq 20); do
    grep -q '^ready\|^error' "$vd/out" 2>/dev/null && break
    kill -0 "$vd_pid" 2>/dev/null || break
    sleep 1  # bounded wait for the helper's ready line
  done
  display="$(grep -m1 '^ready\|^error' "$vd/out" 2>/dev/null || echo "never reported")"
  sleep 3  # new windows open on the virtual main display
fi
echo "app-surface-doom: display: $display"

ws_cpu() {  # WindowServer's CPU seconds so far
  ps -axo comm=,time= | awk '/WindowServer/ { split($2, t, /[:.]/); n = length(t);
    s = (n == 4) ? t[1] * 3600 + t[2] * 60 + t[3] + t[4] / 100 : t[1] * 60 + t[2] + t[3] / 100; print s; exit }'
}

run() {  # NAME ARGS...: one harness run, its JSON with WindowServer's CPU added
  local name="$1"; shift
  local ws0 ws1
  ws0="$(ws_cpu)"
  "$bin/app-surface-pane" --doom "$bin/doom-appsurface" --iwad "$wad" --logs "$out" --json "$out/$name.json" "$@" \
    > "$out/$name.stdout" 2> "$out/$name.stderr" || echo "app-surface-doom: $name exited $?" >&2
  ws1="$(ws_cpu)"
  python3 - "$out/$name.json" "$ws0" "$ws1" <<'PY'
import json, sys
p, a, b = sys.argv[1:]
try:
    r = json.load(open(p))
except Exception as e:
    r = {"error": f"no report: {e}"}
r["windowserver_cpu_s"] = round(float(b or 0) - float(a or 0), 2)
json.dump(r, open(p, "w"), indent=1, sort_keys=True)
PY
  tail -3 "$out/$name.stderr" >&2 || true
}

for path in surface capture; do
  run "play-$path" --mode "$path" --seconds "$seconds" --latency "$latency"
  run "timedemo-$path" --mode "$path" --timedemo
done
run film --mode both --seconds 15 --record "$out/doom-app-surface-vs-capture-120hz.mov"

python3 - "$out" "$display" <<'PY'
import json, os, sys
out, display = sys.argv[1:]
def load(n):
    try:
        return json.load(open(os.path.join(out, n + ".json")))
    except Exception as e:
        return {"error": str(e)}
rows = {}
for path in ("surface", "capture"):
    play, td = load("play-" + path), load("timedemo-" + path)
    pp = (play.get("panes") or [{}])[0]
    tp = (td.get("panes") or [{}])[0]
    lat = pp.get("latency", {})
    rows[path] = {
        "latency_p50_ms": lat.get("p50_ms"), "latency_p95_ms": lat.get("p95_ms"), "latency_n": lat.get("n"),
        "latency_missed": lat.get("missed"), "pane_fps_play": pp.get("pane_fps_mean"),
        "timedemo_fps": tp.get("timedemo_fps"), "timedemo_pane_fps": tp.get("pane_fps_mean"),
        "doom_cpu_s": pp.get("doom_cpu_s"), "pane_cpu_s": play.get("pane_cpu_s"),
        "windowserver_cpu_s": play.get("windowserver_cpu_s"), "wall_s": pp.get("wall_s"),
        "doom_maxrss_mb": pp.get("doom_maxrss_mb"), "pane_maxrss_mb": play.get("pane_maxrss_mb"),
        "error": pp.get("error") or play.get("error"),
    }
film = load("film")
report = {"display": display, "paths": rows, "film": film.get("record")}
json.dump(report, open(os.path.join(out, "report.json"), "w"), indent=1, sort_keys=True)
print("APP_SURFACE_DOOM " + json.dumps(report, sort_keys=True))
PY
