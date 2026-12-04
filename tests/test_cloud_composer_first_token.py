#!/usr/bin/env python3
"""scripts/measure/cloud-composer-first-token.py: the app's `cloud send to first token:` line (CloudSendTimeline.swift)
read into the three budgets (machine ready, Claude ready, first token), and the summary's PASS only when every run met
every budget."""
from __future__ import annotations

import importlib.util
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ccft", ROOT / "scripts/measure/cloud-composer-first-token.py")
ccft = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ccft)

LINE = ("cloud send to first token: 4210 ms; preflight 12, machine.plan 40, machine.connect 300, machine.route 20, "
        "copy 90, open 400, gateway 100, prompt 30, start 200, first token 3018; machine link 280, dial 20; "
        "over the 3000 ms target")
BUDGETS = {"machine_ready_ms": 2000, "agent_ms": 3000, "total_ms": 5000}


def main() -> int:
    row = ccft.parse_line("app: " + LINE)
    assert row["total_ms"] == 4210, row
    assert row["machine_ready_ms"] == 372, row  # the steps up to and including machine.route
    assert row["agent_ms"] == 4210 - 372, row
    assert row["machine_phases"] == {"link": 280, "dial": 20}, row
    assert ("first token", 3018) in row["steps"]
    assert ccft.parse_line("cloud compose prep: copied in 900 ms") is None
    assert ccft.parse_line("cloud send to first token: soon") is None

    text, passed = ccft.summarize([{"run": 1, **row}], BUDGETS)
    assert not passed and "FAIL" in text  # agent 3838 ms is over 3000
    fast = ccft.parse_line(LINE.replace("first token 3018", "first token 1018").replace("4210 ms", "2210 ms"))
    text, passed = ccft.summarize([{"run": 1, **fast}], BUDGETS)
    assert passed and text.endswith("PASS"), text
    text, passed = ccft.summarize([{"run": 1, **fast}, {"run": 2, "error": "no first-token line in 180 s"}], BUDGETS)
    assert not passed and "run 2: FAILED" in text
    assert not ccft.summarize([], BUDGETS)[1]
    print("ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
