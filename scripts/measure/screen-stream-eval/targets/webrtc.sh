#!/usr/bin/env bash
# Screen stream eval target: WebRTC (Packages/Shared/CmuxVNCWebRTC ScreenStreamHost, the iPhone's
# path): `cmux-vnc-host --capture` at its defaults, signaling through the default device hub, and
# the package's own test viewers (RdMarkerClickLatencyTests for latency, StreamWindowTests for a
# passive window) as the viewer. The interface every target implements is in ../README.md.
set -euo pipefail
verb=$1
shift
package="$EVAL_ROOT/Packages/Shared/CmuxVNCWebRTC"
# The host's input rules (see build_host).
rules_dylib() { echo "$EVAL_BIN/libcmux_rd_screen.dylib"; }

now_ms() {
  python3 -c 'import time; print(time.time_ns() // 1_000_000)'
}

host_start() {
  # A host without its rules streams video and drops every input, which reads as "lost 200".
  grep -q CMUX_RD_SCREEN_DYLIB "$EVAL_BIN/cmux-vnc-host" && [[ -f "$(rules_dylib)" ]] || {
    echo "webrtc: cmux-vnc-host has no input rules ($(rules_dylib)): it would drop every key and click" >&2
    return 1
  }
  # Its pairing (a secret) lives in a home of its own inside the target's state directory.
  mkdir -p "$EVAL_STATE/home"
  chmod 700 "$EVAL_STATE/home"
  : >"$EVAL_STATE/host.log"
  CFFIXED_USER_HOME="$EVAL_STATE/home" HOME="$EVAL_STATE/home" \
    "$EVAL_BIN/cmux-vnc-host" --capture --name "screen stream eval" >>"$EVAL_STATE/host.log" 2>&1 &
  echo $! >"$EVAL_STATE/host.pid"
  for _ in $(seq 1 300); do
    if grep -q "waiting for a viewer" "$EVAL_STATE/host.log"; then
      watch_encode
      return 0
    fi
    kill -0 "$(cat "$EVAL_STATE/host.pid")" 2>/dev/null || break
    sleep 0.1 # bounded wait for the host's ready line (30 s: it registers with the device hub)
  done
  echo "webrtc: the host did not get ready" >&2
  tail -20 "$EVAL_STATE/host.log" >&2
  return 1
}

# build_host: cmux-vnc-host, and the rules it reads viewer input with. Since #67405 the host reads
# every viewer message through cmux-rd-screen's `screen_stream_input_read` (libcmux_rd_screen.dylib,
# cmux-tui/crates/cmux-rd-screen-ffi); without the library it drops every key and click while the
# video still streams. A bare `swift build` ships no library, so every daily webrtc and iphone-sim
# run from 2026-12-01 on lost all 200 samples of both inputs (runs 46864677069, 47089558878). The
# wrapper names the library by CMUX_RD_SCREEN_DYLIB; a build without it stops here.
build_host() {
  swift build -c release --package-path "$package" --product cmux-vnc-host
  local tui="$EVAL_ROOT/cmux-tui" target
  (cd "$tui" && cargo build --release -p cmux-rd-screen-ffi)
  target=$(cd "$tui" && cargo metadata --format-version 1 --no-deps | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')
  [[ -f "$target/release/libcmux_rd_screen_ffi.dylib" ]] || {
    echo "webrtc: no libcmux_rd_screen_ffi.dylib under $target/release: the host would drop every input" >&2
    return 1
  }
  cp "$target/release/libcmux_rd_screen_ffi.dylib" "$(rules_dylib)"
  # Run in place: it loads WebRTC.framework from beside it (@rpath), which a copy of it would not find.
  printf '#!/bin/sh\nCMUX_RD_SCREEN_DYLIB="%s" exec "%s/cmux-vnc-host" "$@"\n' "$(rules_dylib)" \
    "$(swift build -c release --package-path "$package" --show-bin-path)" >"$EVAL_BIN/cmux-vnc-host"
  chmod +x "$EVAL_BIN/cmux-vnc-host"
}

# The pairing link: from the host's log, or from the host Mac (CMUX_VNC_STREAM_LINK, peer.py) when
# this viewer runs on another Mac.
link() { [[ -n "${CMUX_VNC_STREAM_LINK:-}" ]] && echo "$CMUX_VNC_STREAM_LINK" || grep -m1 -o 'cmux-vnc://pair[^ ]*' "$EVAL_STATE/host.log"; }

# viewer FILTER LOG: one test viewer from the built test bundle, with the caller's env.
viewer() {
  CMUX_RD_SCREEN_DYLIB="${CMUX_RD_SCREEN_DYLIB:-$(rules_dylib)}" CMUX_VNC_STREAM_LINK=$(link) swift test --skip-build --package-path "$package" --filter "$1" >"$2" 2>&1
}

# The host's `video:` lines (every 3 s) carry libwebrtc's encode time averaged since the stream
# started and the frames encoded so far; a watcher stamps each with the Unix ms it appeared at
# (encode.jsonl), and the report verbs turn consecutive lines into each interval's own mean. It runs
# with the host (host-start to host-stop), and ends by itself when the host process is gone.
watch_encode() {
  python3 -I -u -c '
import json, os, re, sys, time
path, host = sys.argv[1], int(sys.argv[2])
def alive():
    try:
        os.kill(host, 0)
        return True
    except OSError:
        return False
with open(path) as log:
    while alive():
        line = log.readline()
        if not line:
            time.sleep(0.2)  # follow the host log
            continue
        m = re.search(r" encoded (\d+) .* encode ([0-9.]+) ms ", line)
        if m:
            print(json.dumps({"unix_ms": int(time.time() * 1000), "encoded": int(m.group(1)), "mean_ms": float(m.group(2))}), flush=True)
' "$EVAL_STATE/host.log" "$(cat "$EVAL_STATE/host.pid")" >"$EVAL_STATE/encode.jsonl" &
  echo $! >"$EVAL_STATE/encode-watch.pid"
}
stop_watch() {
  [[ -f "$EVAL_STATE/encode-watch.pid" ]] && kill "$(cat "$EVAL_STATE/encode-watch.pid")" 2>/dev/null || true
  rm -f "$EVAL_STATE/encode-watch.pid"
}

case "$verb" in
  build)
    [[ -z "${EVAL_PREBUILT:-}" ]] || { echo "webrtc: no prebuilt= mode (its host runs from its build folder)" >&2; exit 1; }
    build_host
    swift build --package-path "$package" --build-tests
    ;;
  # The host alone, with its rules (the iphone-sim and iphone-link targets run this same host).
  host-build) build_host ;;
  host-start) host_start ;;
  host-stop)
    stop_watch
    if [[ -f "$EVAL_STATE/host.pid" ]]; then
      pid=$(cat "$EVAL_STATE/host.pid")
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 50); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1 # bounded wait for the host to exit and free its port or room (5 s)
      done
      kill -9 "$pid" 2>/dev/null || true
      rm -f "$EVAL_STATE/host.pid"
    fi
    ;;
  latency-view)
    # latency-view INPUT SAMPLES RAW
    input=$1 samples=$2 raw=$3
    # The marker logs its geometry in cmux.rd stream pixels (that stream is capped at 3840 px wide)
    # and in points. The WebRTC host captures the display at its native size, so the reader gets
    # fractions of the frame, which do not depend on either stream's scale: one cell is cell_pt
    # over the display's width in points, and the marker's top is its rd origin over the rd height.
    geometry=$(grep -m1 "stream width" "$EVAL_MARKER_LOG")
    width=${geometry#*stream width }
    width=${width%% *}
    cell=${geometry#*cell }
    cell=${cell%% pt*}
    origin=$(grep -m1 marker-origin "$EVAL_MARKER_LOG")
    top=${origin#marker-origin 0,}
    top=${top%% *}
    display=${geometry#*display \(}
    display=${display%\)*}
    fractions=$(python3 -I -c '
import sys
width, cell, top = float(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
dw, dh = map(float, sys.argv[4].split(","))
print(cell / dw, top / (int(width * dh / dw) & ~1))' "$width" "$cell" "$top" "$display")
    cell_fraction=${fractions% *}
    origin_fraction=${fractions#* }
    kind=key
    [[ $input == pointer ]] && kind=click
    CMUX_RD_MARKER_CELL_FRACTION=$cell_fraction CMUX_RD_MARKER_ORIGIN_Y=$origin_fraction \
      CMUX_RD_MARKER_SAMPLES=$samples CMUX_RD_MARKER_INPUT=$kind \
      viewer RdMarkerClickLatencyTests "$raw" || true
    ;;
  latency-report)
    # latency-report INPUT RAW OUT: RAW.span (the view's start and end, on this Mac's wall clock) cuts
    # the host's encode lines to the view.
    input=$1 raw=$2 out=$3
    python3 -I - "$raw" "$out" "$EVAL_STATE/encode.jsonl" "$raw.span" <<'EOF'
import json, os, sys
line = next((l[len("rdmarker: "):] for l in reversed(open(sys.argv[1]).read().splitlines()) if l.startswith("rdmarker: ")), "")
raw = json.loads(line) if line.strip() else {}
span = json.load(open(sys.argv[4])) if os.path.exists(sys.argv[4]) else {}
lines = [json.loads(l) for l in open(sys.argv[3]) if l.strip()] if os.path.exists(sys.argv[3]) else []
if span:
    lines = [l for l in lines if span["start_unix_ms"] <= l["unix_ms"] <= span["end_unix_ms"]]
# The view's own encode mean: the first and last cumulative lines' difference.
encode = None
if len(lines) >= 2 and lines[-1]["encoded"] > lines[0]["encoded"]:
    a, b = lines[0], lines[-1]
    encode = (b["mean_ms"] * b["encoded"] - a["mean_ms"] * a["encoded"]) / (b["encoded"] - a["encoded"])
rtt, jitter = raw.get("rtt_ms"), raw.get("jitter_buffer_ms")
transport = rtt / 2 + max(jitter, 0) if isinstance(rtt, (int, float)) and rtt >= 0 and isinstance(jitter, (int, float)) else None
decode = raw.get("decode_ms_mean")
json.dump({
    "g2g_ms": raw.get("g2g_ms") or {}, "lost": raw.get("lost"),
    "split": {"input_to_capture_ms": None, "encode_ms": encode, "transport_ms": transport,
              "decode_ms": decode if isinstance(decode, (int, float)) and decode >= 0 else None,
              "method": "webrtc: encode = host totalEncodeTime/framesEncoded over the run, transport = rtt/2 + the viewer's jitter buffer (mostly playout delay on loopback), decode = viewer totalDecodeTime/framesDecoded over the run"},
    "raw": raw,
}, open(sys.argv[2], "w"))
EOF
    ;;
  window-view)
    # window-view SECONDS SNAPSHOT GO RAW
    seconds=$1 snapshot=$2 go=$3 raw=$4
    : >"$raw"
    start_ms=$(now_ms)
    # The viewer creates GO itself at its first frame: swift test holds its output back until the
    # test ends, so a printed line would start the scene late (2026-11-05: GO 60 s late, after the
    # wait below ran out, put typing and scrolling past the window's end).
    CMUX_EVAL_WINDOW_S=$seconds CMUX_EVAL_SNAPSHOT=$snapshot CMUX_EVAL_GO=$go viewer StreamWindowTests "$raw" &
    pid=$!
    for _ in $(seq 1 600); do
      if [[ -e "$go" ]]; then
        first_ms=$(now_ms)
        echo $((first_ms - start_ms)) >"$raw.first"
        break
      fi
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1 # bounded wait for the first frame (60 s: the test viewer starts, then connects)
    done
    [[ -e "$go" ]] || echo "webrtc: no first frame within 60 s; the scene starts anyway" >&2
    touch "$go"
    wait "$pid" || true
    ;;
  window-report)
    # window-report RAW OUT: the per-second rows on the host's wall clock (EVAL_PEER_WALL_OFFSET_MS),
    # each with the host's encode mean over the 3 s interval it falls in.
    raw=$1 out=$2
    python3 -I - "$raw" "$out" "$EVAL_STATE/encode.jsonl" "${EVAL_PEER_WALL_OFFSET_MS:-0}" <<'EOF'
import json, os, sys
lines = [l[len("streamwindow: "):] for l in open(sys.argv[1]) if l.startswith("streamwindow: {")]
if not lines:
    sys.exit("webrtc: the window viewer printed no report")
raw = json.loads(lines[-1])
offset = float(sys.argv[4])
first = None
try:
    if os.path.exists(sys.argv[1] + ".first"):
        first = max(0, int(open(sys.argv[1] + ".first").read().strip()))
except (ValueError, OSError):
    first = None
# Each 3 s interval's own encode mean, from consecutive cumulative lines, given to the seconds it covers.
stamps = [json.loads(l) for l in open(sys.argv[3]) if l.strip()] if os.path.exists(sys.argv[3]) else []
intervals = []
for a, b in zip(stamps, stamps[1:]):
    if b["encoded"] > a["encoded"]:
        intervals.append((a["unix_ms"], b["unix_ms"], (b["mean_ms"] * b["encoded"] - a["mean_ms"] * a["encoded"]) / (b["encoded"] - a["encoded"])))
def encode_at(ms):
    return next((v for start, end, v in intervals if start < ms <= end), None)
series = []
for s in raw["series"]:
    at = round(s["unix_ms"] + offset)
    series.append({"unix_ms": at, "bytes": s["bytes"], "frames": s["frames"],
                   "decode_ms": s["decode_ms_mean"] if s["decode_ms_mean"] >= 0 else None,
                   "encode_ms": encode_at(at), "rtt_ms": s.get("rtt_ms"), "jitter_buffer_ms": s.get("jitter_buffer_ms")})
json.dump({"series": series,
           "extra": {"first_frame_ms": first, "cpu_pct": raw.get("client_cpu_pct"),
                     **{k: raw.get(k) for k in ("codec", "decoder", "packets_lost", "frames_dropped", "freezes")}}}, open(sys.argv[2], "w"))
EOF
    ;;
  *) echo "webrtc.sh: unknown verb $verb" >&2; exit 2 ;;
esac
