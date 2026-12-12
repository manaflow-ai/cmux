#!/usr/bin/env bash
# Goal dev-loop-ceiling: the daemon_restart loop (scripts/measure/dev-loop/daemon_restart.sh) once per build
# setting, on one host in one step, so a setting that shrinks the live daemon build (the swap's biggest part is
# macOS's first-exec scan of a 518 MB debug cmux-tui, about 5 ms per MB) is chosen on numbers before it
# becomes rust-live's default.
#   scripts/measure/dev-loop/daemon_ab.sh OUT [N] [ARMS]
# ARMS: `|`-separated NAME=ENV pairs; ENV is one or more `KEY=VALUE` words for that arm's run (rust-live reads
# CMUX_RUST_LIVE_CODEGEN_UNITS and CMUX_RUST_LIVE_CARGO_CONFIG). The default compares rust-live as it is with
# the dev profile's own codegen units, dependencies at opt-level "s", and a stripped binary.
# Writes OUT/report.json: each arm's p50, ratio, stages, swap parts and binary bytes; a line per arm:
#   DLC-AB NAME: p50 MS ms, ratio R, bytes B
# Fleet Mac:
#   cmux-ci run --class exclusive --os macos --measurement --display --label measure --label gui-session-v1 \
#     --script scripts/measure/dev-loop/daemon_ab.sh --ref SHA --arg .build/dab --arg 5 --artifact .build/dab/report.json
set -uo pipefail
out="${1:?usage: daemon_ab.sh OUT [N] [ARMS]}"
n="${2:-5}"
arms="${3:-base=|units-profile=CMUX_RUST_LIVE_CODEGEN_UNITS=|deps-s=CMUX_RUST_LIVE_CARGO_CONFIG=profile.dev.package.\"*\".opt-level=\"s\"|strip=CMUX_RUST_LIVE_CARGO_CONFIG=profile.dev.strip=\"debuginfo\"|strip-symbols=CMUX_RUST_LIVE_CARGO_CONFIG=profile.dev.strip=\"symbols\"}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
cd "$root"
# The same setup dev-loop-ceiling.sh does: a fleet step checks out no submodules, and the loop builds the app.
for sub in ghostty ghostty-next; do
  [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub" || { echo "daemon_ab: submodule $sub failed" >&2; exit 1; }
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh || { echo "daemon_ab: GhosttyKit download failed" >&2; exit 1; }
fi
names=()
IFS='|' read -ra list < <(printf '%s\n' "$arms")
for arm in "${list[@]}"; do
  name="${arm%%=*}"
  envs="${arm#*=}"
  names+=("$name")
  mkdir -p "$out/$name"
  echo "daemon_ab: arm $name (${envs:-as it is})"
  if [[ -n "$envs" ]]; then
    env "$envs" "$root/scripts/measure/dev-loop/daemon_restart.sh" "$out/$name" "$n" >"$out/$name/log" 2>&1
  else
    "$root/scripts/measure/dev-loop/daemon_restart.sh" "$out/$name" "$n" >"$out/$name/log" 2>&1
  fi
  echo "daemon_ab: arm $name exited $?; last: $(tail -1 "$out/$name/log")"
done
python3 - "$out" "$root/scripts/measure/dev-loop" "${names[@]}" <<'EOF'
import json, pathlib, sys
out, here, names = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3:]
sys.path.insert(0, here)
import bound
report = {}
for name in names:
    try:
        # daemon_restart.json is the raw loop (rounds, floors_ms, graph); the p50, ratio and stages are bound.judge's
        # row. Read as-is, every arm printed p50 None, stages {} (step e110259e089b4abffce4fab5, 2026-11-29).
        raw = json.loads((out / name / "daemon_restart.json").read_text())
        d = bound.judge(raw)
    except Exception as error:
        report[name] = {"error": str(error)}
        continue
    d["error"] = raw.get("error") or (None if d.get("measured") else d.get("why"))
    d.setdefault("first_exec", raw.get("first_exec"))
    report[name] = {k: d.get(k) for k in ("measured", "error", "end_to_end_p50_ms", "simulated_bound_p50_ms",
                                           "ratio", "first_exec", "swap_parts_p50_ms", "crates_p50_s")}
    report[name]["stages"] = {k: [v.get("p50_ms"), v.get("floor_p50_ms")] for k, v in (d.get("stages") or {}).items()}
(out / "report.json").write_text(json.dumps(report, indent=1) + "\n")
for name, r in report.items():
    print(f"DLC-AB {name}: p50 {r.get('end_to_end_p50_ms')} ms, ratio {r.get('ratio')}, "
          f"bytes {(r.get('first_exec') or {}).get('bytes')}, stages {r.get('stages')}, error {r.get('error')}")
EOF
