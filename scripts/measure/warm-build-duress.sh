#!/usr/bin/env bash
# Warm dev/debug build duress: a live loaded-session measurement and an offline chat simulation.
#
#   bash scripts/measure/warm-build-duress.sh --mode live
#   bash scripts/measure/warm-build-duress.sh --mode offline
#
# Live uses the published Linux harness (the same release build and eight streaming chats used by
# session-benches). Offline runs the pane's reducer with no daemon or agent. Both modes leave a
# machine-readable report in FAST_CHECKS_OUT and print one `Duress:` receipt.
set -euo pipefail

mode=all
live_soak_secs=120
live_samples=20
live_soak_ticked=1
offline_turns=120
out="${FAST_CHECKS_OUT:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode)
      [ "$#" -ge 2 ] || { echo "warm-build-duress: --mode needs live, offline or all" >&2; exit 2; }
      mode="$2"
      shift 2
      ;;
    --mode=*) mode="${1#--mode=}"; shift ;;
    mode=*) mode="${1#mode=}"; shift ;;
    --live-soak-secs=*) live_soak_secs="${1#--live-soak-secs=}"; shift ;;
    live_soak_secs=*) live_soak_secs="${1#live_soak_secs=}"; shift ;;
    --live-samples=*) live_samples="${1#--live-samples=}"; shift ;;
    live_samples=*) live_samples="${1#live_samples=}"; shift ;;
    --live-soak-ticked=*) live_soak_ticked="${1#--live-soak-ticked=}"; shift ;;
    live_soak_ticked=*) live_soak_ticked="${1#live_soak_ticked=}"; shift ;;
    --offline-turns=*) offline_turns="${1#--offline-turns=}"; shift ;;
    offline_turns=*) offline_turns="${1#offline_turns=}"; shift ;;
    --out=*) out="${1#--out=}"; shift ;;
    out=*) out="${1#out=}"; shift ;;
    -h|--help)
      sed -n '1,18p' "$0"
      exit 0
      ;;
    *) echo "warm-build-duress: unknown argument $1" >&2; exit 2 ;;
  esac
done

case "$mode" in live|offline|all) ;; *) echo "warm-build-duress: mode must be live, offline or all" >&2; exit 2 ;; esac
case "$live_soak_secs:$live_samples:$offline_turns" in *[!0-9:]*|*::*|:*) echo "warm-build-duress: numeric options must be nonnegative integers" >&2; exit 2 ;; esac

root="$(git rev-parse --show-toplevel)"
# With no --out, measure_out_dir makes a mktemp folder: a name with $$ in the shared temp folder is guessable
# (tests/test_ci_noclobber_sweep.py). The folder is the run's report, so no EXIT trap removes it; out-dir.sh is the
# one helper that keeps such a folder (scripts/measure/tests/mktemp-trap.test.py).
# shellcheck source=scripts/measure/out-dir.sh
source "$(dirname "${BASH_SOURCE[0]}")/out-dir.sh"
out="$(measure_out_dir warm-build-duress.sh "$out")" || exit 2
overall=0

run_live() {
  log="$out/warm-build-duress-live.log"
  set +e
  (
    cd "$root"
    scripts/measure/published-benches-linux.sh \
      parts=build,soak samples="$live_samples" soak_secs="$live_soak_secs" soak_ticked="$live_soak_ticked"
  ) >"$log" 2>&1
  status=$?
  set -e
  python3 - "$log" "$out/warm-build-duress-live.json" "$status" "$live_soak_secs" <<'PY'
import json
import re
import socket
import sys
from pathlib import Path

log, report_path, status, requested = sys.argv[1:]
rows = []
for raw in Path(log).read_text(encoding="utf-8", errors="replace").splitlines():
    at = raw.find("PUBLISHED-BENCH ")
    if at < 0:
        continue
    try:
        value = json.loads(raw[at + len("PUBLISHED-BENCH "):])
    except json.JSONDecodeError:
        continue
    if isinstance(value, dict) and value.get("schema") == "cmux.published-bench.v1":
        rows.append(value)
build = next((r for r in rows if r.get("bench") == "build"), {})
soak = next((r for r in rows if r.get("bench") == "soak"), {})
if not build or not soak:
    print(f"warm-build-duress: live run did not produce build and soak rows (exit {status})", file=sys.stderr)
    raise SystemExit(1)
host = (build.get("host") or soak.get("host") or {}).get("name") or socket.gethostname()
input_stats = soak.get("input_ms") or {}
rss = soak.get("rss_mb") or {}
report = {
    "schema": "cmux.warm-build-duress.v1",
    "mode": "live",
    "agent": "stand-in",
    "host": host,
    "exit": int(status),
    "requested_soak_s": int(requested),
    "warm_build_s": build.get("warm_s"),
    "cold_build_s": build.get("cold_s"),
    "soak_duration_s": soak.get("duration_s"),
    "soak_load_chats": soak.get("load_chats"),
    "soak_input_p50_ms": input_stats.get("p50"),
    "soak_input_p95_ms": input_stats.get("p95"),
    "soak_turn_errors": soak.get("turn_errors"),
    "soak_wall_s": soak.get("wall_s"),
    "soak_rss_growth_mb": (round(rss["end"] - rss["start"], 1)
                            if isinstance(rss.get("start"), (int, float))
                            and isinstance(rss.get("end"), (int, float)) else None),
}
Path(report_path).write_text(json.dumps(report, sort_keys=True) + "\n", encoding="utf-8")
print("Duress: mode=live agent=stand-in host=%s warm_build_s=%s soak_duration_s=%s load_chats=%s input_p95_ms=%s turn_errors=%s wall_s=%s exit=%s" % (
    host, report["warm_build_s"], report["soak_duration_s"], report["soak_load_chats"],
    report["soak_input_p95_ms"], report["soak_turn_errors"], report["soak_wall_s"], status))
print("WARM-BUILD-DURESS " + json.dumps(report, sort_keys=True, separators=(",", ":")))
PY
  parser_status=$?
  if [ "$status" -ne 0 ] || [ "$parser_status" -ne 0 ]; then overall=1; fi
  cat "$log"
}

run_offline() {
  log="$out/warm-build-duress-offline.log"
  trace="$out/warm-build-duress-offline.trace.jsonl"
  set +e
  (
    cd "$root/webviews"
    bun scripts/chat-sim.ts --long "$offline_turns" --trace "$trace"
  ) >"$log" 2>&1
  status=$?
  set -e
  python3 - "$log" "$trace" "$out/warm-build-duress-offline.json" "$status" "$offline_turns" <<'PY'
import json
import re
import sys
from pathlib import Path

log, trace, report_path, status, requested = sys.argv[1:]
text = Path(log).read_text(encoding="utf-8", errors="replace")
summary = None
for line in text.splitlines():
    match = re.search(r"^(long-\d+): (\d+) steps, .* (\d+) s simulated in (\d+) ms; violations ([^;]+);", line)
    if match:
        summary = match.groups()
if summary is None:
    print("warm-build-duress: offline run did not produce a chat-sim summary", file=sys.stderr)
    raise SystemExit(1)
scenario, steps, simulated_s, wall_ms, violation_text = summary
violations = 0 if violation_text == "none" else sum(
    int(part.split("=", 1)[1]) for part in violation_text.split() if "=" in part and part.split("=", 1)[1].isdigit()
)
trace_steps = sum(1 for line in Path(trace).read_text(encoding="utf-8", errors="replace").splitlines() if line.strip()) if Path(trace).exists() else 0
report = {
    "schema": "cmux.warm-build-duress.v1",
    "mode": "offline",
    "agent": "none",
    "transport": "chat-sim",
    "scenario": scenario,
    "requested_turns": int(requested),
    "steps": int(steps),
    "trace_steps": trace_steps,
    "simulated_s": int(simulated_s),
    "wall_ms": int(wall_ms),
    "violations": violations,
    "violation_rules": violation_text,
    "exit": int(status),
}
Path(report_path).write_text(json.dumps(report, sort_keys=True) + "\n", encoding="utf-8")
print("Duress: mode=offline agent=none transport=chat-sim turns=%s steps=%s simulated_s=%s wall_ms=%s violations=%s exit=%s" % (
    requested, steps, simulated_s, wall_ms, violations, status))
print("WARM-BUILD-DURESS " + json.dumps(report, sort_keys=True, separators=(",", ":")))
PY
  parser_status=$?
  if [ "$status" -ne 0 ] || [ "$parser_status" -ne 0 ]; then overall=1; fi
  cat "$log"
}

case "$mode" in
  live) run_live ;;
  offline) run_offline ;;
  all) run_live; run_offline ;;
esac

exit "$overall"
