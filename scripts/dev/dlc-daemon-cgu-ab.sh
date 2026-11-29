#!/usr/bin/env bash
# A/B of daemon_restart (scripts/measure/dev-loop-ceiling.sh, that loop alone) by rust-live's codegen-unit override
# for cmux-tui-core and cmux-tui (CMUX_RUST_LIVE_CODEGEN_UNITS): 1024 (rust-live's default since #61816) against
# the dev profile's own (""), one host, one step. Writes OUT/report.json with each arm's p50, swap, binary bytes
# and first exec. Usage: scripts/dev/dlc-daemon-cgu-ab.sh OUT [N]
set -uo pipefail
out="${1:?usage: dlc-daemon-cgu-ab.sh OUT [N]}"
n="${2:-5}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
for arm in profile 1024; do
  units=""; [[ "$arm" == 1024 ]] && units=1024
  echo "dlc-cgu-ab: arm $arm"
  CMUX_RUST_LIVE_CODEGEN_UNITS="$units" "$root/scripts/measure/dev-loop-ceiling.sh" "$out/$arm" "$n" daemon_restart || true
done
python3 - "$out" <<'EOF'
import json, sys, pathlib
out = pathlib.Path(sys.argv[1])
report = {}
for arm in ("profile", "1024"):
    try:
        d = json.loads((out / arm / "daemon_restart.json").read_text())
    except Exception as error:
        report[arm] = {"error": str(error)}
        continue
    report[arm] = {k: d.get(k) for k in ("end_to_end_p50_ms", "simulated_bound_p50_ms", "ratio", "first_exec",
                                          "swap_parts_p50_ms", "crates_p50_s")}
    report[arm]["stages"] = {k: v.get("p50_ms") for k, v in (d.get("stages") or {}).items()}
(out / "report.json").write_text(json.dumps(report, indent=1) + "\n")
print(json.dumps(report))
for arm, r in report.items():
    print(f"DLC-CGU-AB {arm}: p50 {r.get('end_to_end_p50_ms')} ms, ratio {r.get('ratio')}, "
          f"bytes {(r.get('first_exec') or {}).get('bytes')}, stages {r.get('stages')}")
EOF
