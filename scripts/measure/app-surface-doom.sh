#!/usr/bin/env bash
# App pane option 3 vs option 1, with Doom: the app draws into IOSurfaces the pane hands it
# (cmux-tui/crates/cmux-app-surface) against a ScreenCaptureKit capture of the app's own window. Same Doom, same
# drawing, same pane stand-in (scripts/cmux-next/app-surface/app_surface_pane.m), on a 120 Hz virtual display.
# Per path: key-sent to marker-in-pane latency (p50/p95 ms), frames/s in the pane while Doom plays its demos,
# Doom's -timedemo frames/s, CPU seconds of Doom, of the pane and of WindowServer, and peak RSS. Then a 120 frames/s
# film of both panes side by side.
#
#   cmux-ci run --class isolated --display --label screen-eval-granted --script scripts/measure/app-surface-doom.sh \
#     --ref <sha> --artifact artifacts/app-surface [--arg=--latency=200] [--arg=--seconds=20]
#
# The capture path, the glass observer and the film need Screen Recording, which a fleet step's own processes never
# hold. So the runs go through screen-stream-eval.sh granted-step=app-surface-doom, inside the fleet's granted
# CmuxScreenEvalLauncher.app (--label screen-eval-granted picks a Mac where it holds the grants). Where that cannot
# run, the same runs go direct: the surface path still measures to the pane, and the capture rows say why not.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
cd "$repo"
latency=200 seconds=20 hz=120
if [[ "${1:-}" == --granted ]]; then
  # The runs, under the launcher's grants: the outer run's values, one a line.
  { read -r out; read -r bin; read -r wad; read -r latency; read -r seconds; } <"${2:?--granted FILE}"
  granted=1
else
  granted=0
fi
[[ "$granted" == 1 ]] && set --
for a in "$@"; do
  case "$a" in
    --latency=*) latency="${a#--latency=}" ;;
    --seconds=*) seconds="${a#--seconds=}" ;;
    --hz=*) hz="${a#--hz=}" ;;
    *) echo "app-surface-doom: unknown argument $a" >&2; exit 2 ;;
  esac
done
if [[ "$granted" == 0 ]]; then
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
printf '%s\n' "$display" >"$out/display.txt"

printf '%s\n' "$out" "$bin" "$wad" "$latency" "$seconds" >"$out/granted.args"
rc=0
GITHUB_WORKSPACE="$repo" scripts/ci/frame-pacing/console-session.sh bash scripts/measure/screen-stream-eval.sh \
  granted-step=app-surface-doom "granted-args=$out/granted.args" >"$out/granted.log" 2>&1 || rc=$?
tail -5 "$out/granted.log"
if [[ ! -f "$out/report.json" ]]; then
  echo "app-surface-doom: no granted run (exit $rc); running direct, without Screen Recording"
  bash "$0" --granted "$out/granted.args"
fi
exit 0
fi
display="$(cat "$out/display.txt" 2>/dev/null || echo unknown)"
# --glass: a display stream over the panes times key to pixel on screen too (it needs Screen Recording; without
# it the pane says so and times key to frame-in-pane only).
glass=(--glass)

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
  run "play-$path" --mode "$path" --seconds "$seconds" --latency "$latency" ${glass[@]+"${glass[@]}"}
  run "timedemo-$path" --mode "$path" --timedemo
done
# The film. The pane records its own window with ScreenCaptureKit where this process holds Screen Recording; a fleet
# step never does, so the display is also recorded through CuaDriver, the fleet's granted recorder
# (scripts/measure/launch_reveal_record.py). Both panes when the capture path can run here, else the surface pane.
film_mode=both
grep -q "declined" "$out/play-capture.stderr" 2>/dev/null && film_mode=surface
python3 scripts/measure/launch_reveal_record.py record "$out/cua-film" 20 > "$out/cua-film.log" 2>&1 &
cua_pid=$!
for _ in $(seq 30); do grep -q '^READY\|^CANNOT' "$out/cua-film.log" 2>/dev/null && break; sleep 0.5; done
run film --mode "$film_mode" --seconds 15 --record "$out/doom-app-surface-120hz-self.mov"
wait "$cua_pid" || true
video="$(sed -n 's/^VIDEO //p' "$out/cua-film.log" | tail -1)"
if [[ -n "$video" && -f "$video" ]]; then
  cp "$video" "$out/doom-app-surface-120hz.${video##*.}"
fi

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
        "glass_p50_ms": (lat.get("glass") or {}).get("p50_ms"), "glass_p95_ms": (lat.get("glass") or {}).get("p95_ms"),
        "glass_n": (lat.get("glass") or {}).get("n"),
        "timedemo_fps": tp.get("timedemo_fps"), "timedemo_pane_fps": tp.get("pane_fps_mean"),
        "doom_cpu_s": pp.get("doom_cpu_s"), "pane_cpu_s": play.get("pane_cpu_s"),
        "windowserver_cpu_s": play.get("windowserver_cpu_s"), "wall_s": pp.get("wall_s"),
        "doom_maxrss_mb": pp.get("doom_maxrss_mb"), "pane_maxrss_mb": play.get("pane_maxrss_mb"),
        "error": pp.get("error") or play.get("error"),
    }
film = load("film")
films = sorted(f for f in os.listdir(out) if f.startswith("doom-app-surface") and f.endswith((".mov", ".mp4")))
report = {"display": display, "paths": rows, "film": film.get("record"), "film_files": films}
json.dump(report, open(os.path.join(out, "report.json"), "w"), indent=1, sort_keys=True)
print("APP_SURFACE_DOOM " + json.dumps(report, sort_keys=True))
PY
