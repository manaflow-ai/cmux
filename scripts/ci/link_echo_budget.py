#!/usr/bin/env python3
"""Key-to-echo p95 budget for the iPhone terminal's link (Leo, 2026-11-29: "THE TERMINAL THING" /
"THE TYPING THE BEHAVIOUR ETC").

Runs cmux-mobile-link's `link_stream_bench --workload echo-flood` (keystrokes on the input lane, their echo on
the main stream behind another channel's flood, over a real WireGuard link with direct and TURN paths) in two
rows and fails when a row's key-to-echo p95 is over its budget. Each row runs RUNS times and the median p95
decides, so one noisy run on a shared runner does not fail a pull request; a regression that moves every run
(an echo queued behind bulk, a stall on a path, a send gate waiting) does.

Rows and budgets (measured 2026-11-29 on a 16 vCPU lane VM, 5 runs each, CMUX_LINK_INPUT_COPY on/off):
  paced:     --flood-mbps 20, p95 4.6-6.7 ms                                budget 15 ms
  saturated: --flood-mbps 0 (the reader always has flood), p95 9.1-18.9 ms   budget 30 ms
The gate trips on the link before its datagram classes (CMUX_LINK_CLASSES=off: saturated p95 38.1 ms).
The 2.3 s echo stalls #63575 fixed and the bulk-backlog spikes #61446 fixed are each far past these.

  python3 scripts/ci/link_echo_budget.py --bench PATH [--runs 3] [--json OUT]
"""
from __future__ import annotations

import argparse
import json
import statistics
import subprocess
import sys

ROWS = {
    "paced": (["--flood-mbps", "20"], 15.0),
    "saturated": (["--flood-mbps", "0"], 30.0),
}
COMMON = ["--workload", "echo-flood", "--row", "both", "--lan-rtt", "2", "--relay-rtt", "40", "--seconds", "8"]


def run_once(bench: str, extra: list[str]) -> dict:
    out = subprocess.run([bench, *COMMON, *extra], capture_output=True, text=True, timeout=180, check=True).stdout
    line = [l for l in out.splitlines() if l.startswith("{")][-1]
    return json.loads(line)


def rolled_back(row: dict) -> bool:
    """Whether ROW is the pre-echo-flood bench's remote desktop row: that bench ignores --workload and prints
    input_to_photon_ms with no echo_ms. Any other row without echo_ms still fails (a KeyError, as before)."""
    return "echo_ms" not in row and "input_to_photon_ms" in row


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bench", required=True)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--json")
    args = parser.parse_args()
    report, failed = {}, []
    for name, (extra, budget) in ROWS.items():
        p95s, missing = [], 0
        for _ in range(args.runs):
            row = run_once(args.bench, extra)
            if rolled_back(row):
                print("LINK_ECHO_BUDGET skipped: this link_stream_bench has no echo-flood workload (it printed the "
                      "remote desktop row, input_to_photon_ms, no echo_ms): #73277 put the iPhone link back to "
                      "2026-11-22, before the workload; the budget comes back with it")
                return 0
            p95s.append(row["echo_ms"]["p95"])
            missing += row.get("echo_missing", 0)
        median = statistics.median(p95s)
        ok = median <= budget and missing == 0
        report[name] = {"p95_ms": p95s, "median_p95_ms": median, "budget_ms": budget, "echo_missing": missing, "ok": ok}
        print(f"LINK_ECHO_BUDGET {name}: p95 runs {p95s} median {median} ms, budget {budget} ms, missing {missing}: {'ok' if ok else 'OVER'}")
        if not ok:
            failed.append(name)
    if args.json:
        with open(args.json, "w") as f:
            json.dump(report, f, indent=2)
    if failed:
        print(f"key-to-echo over budget: {', '.join(failed)} (run the bench before and after your change: "
              "cargo run --release -p cmux-mobile-link --example link_stream_bench -- --workload echo-flood ...)")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
