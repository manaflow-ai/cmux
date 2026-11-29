#!/usr/bin/env python3
"""scripts/ci/cloud_journey_step_stats.py: per-step rates, p50/p95 and the chat start rate from journey step tables."""
from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("stats", ROOT / "scripts/ci/cloud_journey_step_stats.py")
stats = importlib.util.module_from_spec(spec)
sys.modules["stats"] = stats
spec.loader.exec_module(stats)

HEAD = "| result | step | ms | detail |\n|---|---|---:|---|\n"
PASS = ("PASS: Cloud journey on `prod`\n\n" + HEAD +
        "| pass | create machine | 14000 | vm_1 status provisioning |\n"
        "| pass | running (status) | 300 | host h |\n"
        "| pass | start agent (claude) | 9000 | session s |\n"
        "| pass | send chat | 200 | hi |\n"
        "| pass | reply | 8000 | I'm on Earth. |\n"
        "| skip | cold create (asked size) | 0 | --skip cold |\n"
        "| pass | delete | 2000 | deleted |\n")
# Run 46175571694: the agent's acpmux was not there.
START_FAIL = ("FAIL: Cloud journey on `prod`\n\n" + HEAD +
              "| pass | create machine | 20000 | vm_2 |\n"
              "| **FAIL** | start agent (claude) | 120000 | refused: agent_session.unavailable harness=-: this daemon has no acpmux |\n"
              "| pass | delete | 3000 | deleted |\n")
# Run 46198513827: the probe's own login was spent; no machine was created.
SPENT = ("FAIL: Cloud journey on `prod`\n\n" + HEAD +
         "| **FAIL** | pass Claude login | 0 | You've hit your usage limit: infra: claude login spent (all 1 slots); no machine was created |\n")
# Run 46172498254: the start passed, a later cold create failed: not a start failure.
LATE_FAIL = PASS.replace("PASS:", "FAIL:").replace(
    "| skip | cold create (asked size) | 0 | --skip cold |", "| **FAIL** | cold create (asked size) | 5000 | exec: HTTP 502 \"vm_unavailable\" |")


def tree(runs: dict) -> Path:
    d = Path(tempfile.mkdtemp())
    for run, (row, text) in runs.items():
        (d / run / row).mkdir(parents=True)
        (d / run / row / "summary.md").write_text(text)
    return d


class StepStats(unittest.TestCase):
    def test_parse_reads_bold_fail_and_drops_parenthesised_names(self):
        run = stats.parse(START_FAIL)
        self.assertFalse(run["passed"])
        self.assertEqual([(r["result"], r["step"]) for r in run["rows"]],
                         [("pass", "create machine"), ("fail", "start agent"), ("pass", "delete")])

    def test_verdicts(self):
        self.assertEqual(stats.start_verdict(stats.parse(PASS)), ("ok", ""))
        self.assertEqual(stats.start_verdict(stats.parse(START_FAIL)), ("fail", "start agent"))
        self.assertEqual(stats.start_verdict(stats.parse(SPENT))[0], "skip")
        self.assertEqual(stats.start_verdict(stats.parse(LATE_FAIL)), ("ok", ""))

    def test_rates_and_percentiles(self):
        runs = [{"run": str(i), "row": "r", "at": None, **stats.parse(t)}
                for i, t in enumerate([PASS, PASS, START_FAIL, SPENT, LATE_FAIL])]
        s = stats.stats(runs)
        self.assertEqual((s["start"]["ok"], s["start"]["fail"], s["start"]["skip"]), (3, 1, 1))
        self.assertEqual(s["start"]["rate"], 0.75)
        self.assertEqual(s["start"]["failed_at"], {"start agent": 1})
        by = {r["step"]: r for r in s["steps"]}
        self.assertEqual((by["start agent"]["pass"], by["start agent"]["fail"]), (3, 1))
        self.assertEqual(by["create machine"]["p50_ms"], 14000)
        self.assertEqual(by["create machine"]["p95_ms"], 20000)
        self.assertEqual((by["cold create"]["pass"], by["cold create"]["fail"]), (0, 1))  # skips are not judged

    def test_windows_by_run_time(self):
        root = tree({"1": ("cloud-journey-prod-claude-stub", PASS), "2": ("cloud-journey-prod-codex-stub", START_FAIL),
                     "3": ("cloud-journey-prod-claude-real", PASS)})
        runs = root / "runs.json"
        runs.write_text(json.dumps({"1": "2026-11-29T02:30:00Z", "2": "2026-11-29T01:00:00Z",
                                    "3": "2026-11-27T01:00:00Z"}))
        out = root / "out.json"
        stats.main([str(root), "--runs", str(runs), "--now", "2026-11-29T03:00:00Z", "--json", str(out)])
        got = json.loads(out.read_text())
        self.assertEqual((got["1h"]["runs"], got["1h"]["start"]["rate"]), (1, 1.0))
        self.assertEqual((got["24h"]["runs"], got["24h"]["start"]["rate"]), (2, 0.5))

    def test_report_names_skips_and_failures(self):
        runs = [{"run": "9", "row": "r", "at": None, **stats.parse(t)} for t in (SPENT, START_FAIL)]
        text = stats.report("Last 1h", stats.stats(runs), "https://x/runs")
        self.assertIn("chat starts 0.0% (below 99%)", text)
        self.assertIn("1 skipped", text)
        self.assertIn("at start agent", text)


if __name__ == "__main__":
    unittest.main()
