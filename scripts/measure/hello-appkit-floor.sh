#!/usr/bin/env bash
# The LaunchServices floor for any AppKit app's first window on a warm relaunch.
# Builds a one-window AppKit app with swiftc (ad-hoc signed, no Xcode project), then launches
# it REPS times through LaunchServices and reports, in ms after the open request:
#   proc_start (kernel p_starttime), main, did_finish_launching, first CATransaction commit
#   after the window is ordered front, and the window's occlusion state turning visible.
# Two arms, alternating per rep: `open -a` (a CLI request, as asked) and NSWorkspace.openApplication
# from an already-running process (what the Dock does, without `open`'s own exec).
# One priming launch per arm first (warm). Each launch quits on its own and the next waits for its exit.
#
# window_pair=1 compares the same binary with its window ordered before NSApplication.run() and in
# applicationDidFinishLaunching. It uses the launch-ready screen probe for both arms on the same worker.
# Usage: scripts/measure/hello-appkit-floor.sh [reps=12] [gap_ms=1000] [window_pair=0]
# Fleet: cmux-ci run --class light --measurement --label measure --display \
#          --script scripts/measure/hello-appkit-floor.sh --ref SHA --queue-timeout 20
# Measurement only. Writes nothing outside its own temp dir, which it removes.
set -euo pipefail
# Launches only work from the console user's GUI session: run the whole step there (build included, so its files
# belong to that user).
if [[ "${1:-}" != inner ]]; then
  ROOT="$(git rev-parse --show-toplevel)"
  cd "$ROOT"
  GITHUB_WORKSPACE="$ROOT" exec scripts/ci/frame-pacing/console-session.sh "$ROOT/scripts/measure/hello-appkit-floor.sh" inner "$@"
fi
shift
REPS=12
GAP_MS=1000
WINDOW_PAIR=0
for a in "$@"; do
  case "$a" in
    reps=*) REPS="${a#reps=}" ;;
    gap_ms=*) GAP_MS="${a#gap_ms=}" ;;
    window_pair=0|window_pair=1) WINDOW_PAIR="${a#window_pair=}" ;;
    *) echo "unknown arg $a" >&2; exit 2 ;;
  esac
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hello-floor.XXXXXX")"
APP_ID="dev.cmux.measure.hellofloor.$$"
cleanup() {
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$WORK/HelloFloor.app" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== host (manager=$(launchctl managername 2>/dev/null) user=$(id -un))"
echo "host=$(scutil --get ComputerName 2>/dev/null || hostname) model=$(sysctl -n hw.model) cpu=$(sysctl -n machdep.cpu.brand_string)"
sw_vers | tr '\n' ' '; echo
echo "load_before=$(sysctl -n vm.loadavg)"
xcrun swiftc --version 2>&1 | head -1

source scripts/measure/hello-floor-app.sh

cat >"$WORK/launcher.swift" <<'SWIFT'
import AppKit
import Darwin

// launcher APP OUT REPS GAP_MS
setvbuf(stdout, nil, _IOLBF, 0)
let a = CommandLine.arguments
let appURL = URL(fileURLWithPath: a[1])
let out = a[2]
let reps = Int(a[3])!
let gapMs = Int(a[4])!
let keys = ["proc_start", "main", "did_finish_launching", "ordered_front", "commit", "visible"]
setenv("HELLO_FLOOR_OUT", out, 1)

func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_REALTIME) }
func waitFile(_ p: String, timeoutMs: Int) -> String? {
  let end = now() + UInt64(timeoutMs) * 1_000_000
  while now() < end {
    if let s = try? String(contentsOfFile: p, encoding: .utf8), s.hasSuffix("\n") { return s }
    usleep(500)
  }
  return nil
}
func waitGone(_ pid: pid_t) {
  for _ in 0..<2000 {
    if kill(pid, 0) != 0 { return }
    usleep(5000)
  }
}

func launchOnce(_ arm: String) -> [String: Double]? {
  unlink(out)
  let t0 = now()
  if arm == "open" {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-a", appURL.path]
    p.environment = ProcessInfo.processInfo.environment
    try! p.run()
  } else {
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.environment = ["HELLO_FLOOR_OUT": out]
    cfg.activates = true
    NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, err in
      if let err { FileHandle.standardError.write("openApplication: \(err)\n".data(using: .utf8)!) }
    }
  }
  guard let s = waitFile(out, timeoutMs: 15000),
        let obj = try? JSONSerialization.jsonObject(with: s.data(using: .utf8)!) as? [String: NSNumber] else {
    print("arm=\(arm) TIMEOUT"); return nil
  }
  var row: [String: Double] = [:]
  for k in keys { if let v = obj[k]?.uint64Value, v > 0 { row[k] = Double(Int64(v) - Int64(t0)) / 1e6 } }
  if let pid = obj["pid"]?.int32Value { waitGone(pid) }
  return row
}

var rows: [String: [[String: Double]]] = ["open": [], "workspace": []]
for arm in ["open", "workspace"] { _ = launchOnce(arm); usleep(UInt32(gapMs) * 1000) } // priming
for i in 0..<reps {
  for arm in (i % 2 == 0 ? ["open", "workspace"] : ["workspace", "open"]) {
    if let r = launchOnce(arm) {
      rows[arm]!.append(r)
      print("rep=\(i) arm=\(arm) " + keys.map { k in "\(k)=" + (r[k].map { String(format: "%.1f", $0) } ?? "-") }.joined(separator: " "))
    }
    usleep(UInt32(gapMs) * 1000)
  }
}
func pct(_ xs: [Double], _ p: Double) -> Double {
  let s = xs.sorted(); if s.isEmpty { return .nan }
  let idx = min(s.count - 1, Int((p * Double(s.count - 1)).rounded(.up)))
  return s[idx]
}
func median(_ xs: [Double]) -> Double {
  let s = xs.sorted(); if s.isEmpty { return .nan }
  return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}
print("== summary (ms after the open request; n per arm)")
for arm in ["open", "workspace"] {
  let rs = rows[arm]!
  print("arm=\(arm) n=\(rs.count) " + keys.map { k in
    let xs = rs.compactMap { $0[k] }
    return "\(k)=p50:\(String(format: "%.1f", median(xs)))/p95:\(String(format: "%.1f", pct(xs, 0.95)))/min:\(String(format: "%.1f", xs.min() ?? .nan))"
  }.joined(separator: " "))
}
SWIFT

echo "== build"
t=$(date +%s)
hello_floor_app "$WORK" "$APP_ID"
codesign -dv "$WORK/HelloFloor.app" 2>&1 | grep -E 'Signature|Identifier' || true
echo "built in $(( $(date +%s) - t ))s; exe $(stat -f %z "$WORK/HelloFloor.app/Contents/MacOS/HelloFloor") bytes"

if [[ "$WINDOW_PAIR" == 0 ]]; then
  xcrun swiftc -O -target "$(uname -m)-apple-macos13.0" -o "$WORK/launcher" "$WORK/launcher.swift"
  echo "== launches reps=$REPS gap_ms=$GAP_MS"
  # `open -a` does not pass the launcher's environment, so both arms use the app's default out path.
  OUT=/tmp/hello-floor-out.json
  "$WORK/launcher" "$WORK/HelloFloor.app" "$OUT" "$REPS" "$GAP_MS"
fi

# Third arm: the same app through launch-ready.sh's own probe (scripts/measure/launch-ready.swift, the harness the
# NIGHTLY number comes from: NSWorkspace.openApplication with a new instance, CGWindowList polled every 1 ms), so the
# floor and the NIGHTLY share one harness. Its times are ms from process start; request_to_start is before it.
echo "== launch-ready probe arm reps=$REPS"
xcrun swiftc -O -o "$WORK/launch-ready" scripts/measure/launch-ready.swift >"$WORK/probe-swiftc.log" 2>&1 \
  || { echo "probe build failed"; cat "$WORK/probe-swiftc.log"; exit 3; }
mkdir -p "$WORK/probe-home"
if [[ "$WINDOW_PAIR" == 1 ]]; then
  CPUS="$(sysctl -n hw.logicalcpu)"
  GAP_SECONDS="$(awk -v ms="$GAP_MS" 'BEGIN {print ms/1000}')"
  run_window_arm() {
    local arm="$1" rep="$2" label="$1-$2" modes=plain,hello-floor load_1m result
    if [[ "$arm" == early ]]; then modes+=,early-window; fi
    load_1m="$(sysctl -n vm.loadavg | awk '{print $2}')"
    if ! result="$("$WORK/launch-ready" "$WORK/HelloFloor.app" "$WORK/probe-home" "$label" 0.3 "$WORK/hf.sock" "$modes" \
      2>>"$WORK/probe-run.log" | sed -n 's/^LR-RUN //p')"; then
      echo "probe $label failed: $result" >&2
      return 1
    fi
    if [[ "$rep" == prime ]]; then return 0; fi
    python3 -I - "$arm" "$rep" "$load_1m" "$CPUS" "$result" "$WORK/probe-home/t/hello-floor-$label.json" <<'PY' | tee -a "$WORK/pairs.jsonl"
import json
import sys
from pathlib import Path

arm, rep, load, cpus, result, marks_file = sys.argv[1:]
probe = json.loads(result)
ordered_ms = None
delegate_finished_ms = None
try:
    marks = json.loads(Path(marks_file).read_text())
    requested_early = marks["ordered_front"] < marks["did_finish_launching"]
    ordered_as_requested = (requested_early == (arm == "early") and marks["pid"] == probe["pid"]
                            and 0 < marks["proc_start"] <= marks["main"])
    if ordered_as_requested:
        ordered_ms = round((marks["ordered_front"] - marks["proc_start"]) / 1e6, 1)
        delegate_finished_ms = round((marks["did_finish_launching"] - marks["proc_start"]) / 1e6, 1)
except (OSError, ValueError, KeyError):
    ordered_as_requested = False

print(json.dumps(dict(arm=arm, rep=int(rep), load_1m=float(load), cpus=int(cpus),
                      ordered_as_requested=ordered_as_requested, window_ms=probe["window_on_screen"],
                      ordered_ms=ordered_ms, delegate_finished_ms=delegate_finished_ms,
                      finished_launching_ms=probe["finished_launching"])))
PY
  }

  run_window_arm late prime
  run_window_arm early prime
  : >"$WORK/pairs.jsonl"
  for ((i = 0; i < REPS; i++)); do
    arms=(late early)
    if ((i % 2)); then arms=(early late); fi
    for arm in "${arms[@]}"; do
      sleep "$GAP_SECONDS"
      run_window_arm "$arm" "$i" || true
    done
  done
  python3 -I - "$WORK/pairs.jsonl" <<'PY'
import json
import statistics
import sys

pairs = {}
for line in open(sys.argv[1]):
    row = json.loads(line)
    if row["ordered_as_requested"] and row["window_ms"] is not None:
        pairs.setdefault(row["rep"], {})[row["arm"]] = row

complete = [pair for pair in pairs.values() if len(pair) == 2]
quiet = [pair for pair in complete if all(row["load_1m"] <= row["cpus"] * 0.5 for row in pair.values())]
for label, group in [("all", complete), ("quiet", quiet)]:
    if group:
        early = [pair["early"]["window_ms"] for pair in group]
        late = [pair["late"]["window_ms"] for pair in group]
        delta = statistics.median(before - after for before, after in zip(late, early))
        print(f"window_pair {label} n={len(group)} early_p50={statistics.median(early):.1f} "
              f"early_min={min(early):.1f} late_p50={statistics.median(late):.1f} "
              f"late_min={min(late):.1f} paired_saving_p50={delta:.1f}")
    else:
        print(f"window_pair {label} n=0")
if not complete:
    sys.exit("hello-appkit-floor: no paired launches ordered a visible window in both arms")
PY
  echo "load_after=$(sysctl -n vm.loadavg)"
  exit 0
fi
"$WORK/launch-ready" "$WORK/HelloFloor.app" "$WORK/probe-home" prime 0.3 "$WORK/hf.sock" >"$WORK/probe-prime.txt" 2>&1 || true
: >"$WORK/probe.jsonl"
for i in $(seq 1 "$REPS"); do
  sleep "$(awk "BEGIN{print $GAP_MS/1000}")"
  "$WORK/launch-ready" "$WORK/HelloFloor.app" "$WORK/probe-home" "run$i" 0.3 "$WORK/hf.sock" 2>/dev/null \
    | grep '^LR-RUN ' | sed 's/^LR-RUN //' | tee -a "$WORK/probe.jsonl" \
    | python3 -I -c 'import json,sys; r=json.loads(sys.stdin.read()); print("probe", r["label"], "request_to_start=%s window_on_screen=%s finished_launching=%s" % (r["request_to_start"], r["window_on_screen"], r["finished_launching"]))' || echo "probe run$i failed"
done
python3 -I -c '
import json, sys, statistics
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
def p(xs, q):
    xs = sorted(x for x in xs if x is not None)
    if not xs: return None
    import math
    return xs[min(len(xs) - 1, math.ceil(q * (len(xs) - 1)))]
for k in ("request_to_start", "finished_launching", "window_on_screen", "request_to_window"):
    xs = [r.get(k) if k != "request_to_window" else (None if r.get("window_on_screen") is None else r["request_to_start"] + r["window_on_screen"]) for r in rows]
    xs = [x for x in xs if x is not None]
    print("probe_summary n=%d %s p50=%.1f p95=%.1f min=%.1f" % (len(xs), k, statistics.median(xs), p(xs, 0.95), min(xs)) if xs else "probe_summary %s none" % k)
' "$WORK/probe.jsonl"
# A floor with no samples is no floor: fail the step so a receipt never reads it as a measurement.
if ! grep -q . "$WORK/probe.jsonl"; then
  echo "hello-appkit-floor: no launch produced a sample (see the open errors above)" >&2
  rm -f "$OUT" "$OUT.tmp"
  exit 4
fi

rm -f "$OUT" "$OUT.tmp"
echo "load_after=$(sysctl -n vm.loadavg)"
