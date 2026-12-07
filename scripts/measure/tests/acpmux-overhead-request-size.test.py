#!/usr/bin/env python3
"""The parity gate's request size (cmux#65869): it reads KB per model request (request_kb_each), not the
run's total (request_kb), which grows with the bench's request count at the same per-request cost: #66544
made the tool turn 5 calls and moved codex from +18 to +115 KB with no change to what acpmux sends. Every
allowance in acpmux-overhead-budgets.json names a metric the gate checks, and the request-size ones stay
at the per-request cost measured on the 2026-11-28 bench; a larger one is growth to trim, not budget."""
import importlib.util
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BENCH = ROOT / "scripts/cmux-next/acpmux-overhead-bench.py"
GATE = ROOT / "scripts/measure/acpmux-overhead.sh"
BUDGETS = ROOT / "scripts/measure/acpmux-overhead-budgets.json"
# KB acpmux may add to each model request, per harness (cmux tool list + guidance), 2026-11-28 bench; gemini and pi
# send the same tool list and guidance as Codex, measured the same size on run 46988811184 (2026-12-02, #73775).
PINNED_KB_EACH = {"codex": 7, "opencode": 16, "gemini": 7, "pi": 7}

spec = importlib.util.spec_from_file_location("overhead_request_size", BENCH)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


def gated_metrics():
    m = re.search(r'for m in \(([^)]*)\):\n\s+delta = s\["delta_p50"\]\[m\]', GATE.read_text())
    assert m, "the gate's metric loop moved; update this test"
    return set(re.findall(r'"([a-z_]+)"', m.group(1)))


class RequestSize(unittest.TestCase):
    def test_gate_reads_per_request_size_not_the_run_total(self):
        gated = gated_metrics()
        self.assertIn("request_kb_each", gated)
        self.assertNotIn("request_kb", gated)
        self.assertIn("request_kb_each", bench.METRICS)

    def test_every_budget_names_a_gated_metric(self):
        gated = gated_metrics()
        for h, metrics in json.loads(BUDGETS.read_text())["budgets"].items():
            for m in metrics:
                self.assertIn(m, gated, f"{h}.{m}: an allowance the gate never reads")

    def test_request_size_allowances_stay_pinned(self):
        budgets = json.loads(BUDGETS.read_text())["budgets"]
        for h, metrics in budgets.items():
            if "request_kb_each" in metrics:
                self.assertIn(h, PINNED_KB_EACH, f"{h}: a new request-size allowance; trim the tools instead")
                self.assertLessEqual(metrics["request_kb_each"]["ms"], PINNED_KB_EACH[h],
                                     f"{h}: acpmux adds more to each request; trim at the cause")

    def test_per_request_size_is_independent_of_request_count(self):
        stand = bench.StandIn()
        try:
            for n in (3, 9):
                n0, b0 = stand.counts()
                for _ in range(n):
                    stand.hit("POST /v1/responses", 6 * 1024)
                n1, b1 = stand.counts()
                self.assertEqual(round((b1 - b0) / 1024 / (n1 - n0), 1), 6.0)
        finally:
            stand.server_close()


if __name__ == "__main__":
    unittest.main()
