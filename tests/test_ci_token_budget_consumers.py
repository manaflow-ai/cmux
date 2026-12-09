#!/usr/bin/env python3
"""Detector: the sampler names the workflows that drained the GITHUB_TOKEN pool.

2026-12-09 the pool sat at 0 from about 17:27Z and the sampler could say how
fast it drained but not who drained it.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import pathlib
import tempfile
import unittest
import urllib.error

ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("sampler", ROOT / "scripts/ci/token_budget_sampler.py")
sampler = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sampler)
WORKFLOW = ROOT / ".github/workflows/ci-token-budget-sampler.yml"
RESET = 1796842800


def csv_file(rows):
    handle = tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False)
    handle.write("time,remaining,used,limit,reset\n")
    for stamp, used in rows:
        handle.write(f"{stamp},{5000 - used},{used},5000,{RESET}\n")
    handle.close()
    return handle.name


RUNS = [
    {"id": 1, "name": "cmux-tui artifacts", "status": "completed", "run_started_at": "2026-12-09T17:00:00Z", "updated_at": "2026-12-09T17:20:00Z"},
    {"id": 2, "name": "cmux-tui artifacts", "status": "in_progress", "run_started_at": "2026-12-09T17:09:00Z", "updated_at": "2026-12-09T17:09:00Z"},
    {"id": 3, "name": "pr-labels", "status": "completed", "run_started_at": "2026-12-09T17:00:00Z", "updated_at": "2026-12-09T17:06:00Z"},
]


class ConsumersTest(unittest.TestCase):
    def run_consumers(self, rows, runs):
        path = csv_file(rows)
        self.addCleanup(os.unlink, path)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = sampler.consumers([path], "tok", "o/r", None, runs=runs,
                                     now=lambda: sampler._epoch("2026-12-09T17:30:00Z"))
        return code, out.getvalue()

    def test_spend_goes_to_the_runs_in_progress(self):
        # 17:05-17:07: runs 1 and 3 (100 each); 17:10-17:12: runs 1 and 2 (300 each).
        code, out = self.run_consumers(
            [("2026-12-09T17:05:00Z", 1000), ("2026-12-09T17:07:00Z", 1200),
             ("2026-12-09T17:10:00Z", 1200), ("2026-12-09T17:12:00Z", 1800)],
            lambda *_: RUNS)
        self.assertEqual(code, 0)
        lines = [line for line in out.splitlines() if line.startswith("token-budget-consumer:")]
        self.assertIn("workflow=cmux-tui artifacts", lines[0])
        self.assertIn("est_units=700", lines[0])
        self.assertIn("runs=2", lines[0])
        self.assertIn("top_run=1", lines[0])
        self.assertIn("est_units=100", lines[1])
        self.assertIn("workflow=pr-labels", lines[1])
        self.assertIn("token-budget-top-run: run=1 est_units=400", out)

    def test_a_reset_is_not_spend(self):
        workflows, _ = sampler.attribute(
            [(0.0, 4000, RESET), (5.0, 10, RESET + 3600)], [{"id": 1, "name": "x", "status": "in_progress", "run_started_at": "1970-01-01T00:00:00Z"}], 10.0)
        self.assertEqual(workflows, {})

    def test_failed_listing_warns_and_stays_green(self):
        def dry(*_):
            raise urllib.error.URLError("403 rate limited")
        code, out = self.run_consumers([("2026-12-09T17:05:00Z", 1), ("2026-12-09T17:06:00Z", 2)], dry)
        self.assertEqual(code, 0)
        self.assertIn("::warning title=GITHUB_TOKEN consumers unread::", out)

    def test_listing_slices_the_window_past_the_1000_run_cap(self):
        calls = []

        class Body(io.StringIO):
            def __enter__(self):
                return self

        def fake(request, timeout=0):
            calls.append(request.full_url)
            return Body('{"workflow_runs": [' + ",".join(["{}"] * (100 if len(calls) % 3 else 5)) + "]}")

        original = sampler.urllib.request.urlopen
        sampler.urllib.request.urlopen = fake
        self.addCleanup(setattr, sampler.urllib.request, "urlopen", original)
        runs = sampler.list_runs("t", "o/r", sampler._epoch("2026-12-09T17:17:22Z"), sampler._epoch("2026-12-09T17:37:17Z"))
        self.assertIn("created=2026-12-09T17:07:22Z..2026-12-09T17:12:21Z", calls[0])
        self.assertIn("..2026-12-09T17:37:16Z", calls[-1])
        self.assertEqual(len(calls), 18)
        self.assertEqual(len(runs), 1230)

    def test_workflow_runs_the_step_with_actions_read(self):
        text = WORKFLOW.read_text()
        self.assertIn("token_budget_sampler.py consumers", text)
        self.assertIn("actions: read", text)


if __name__ == "__main__":
    unittest.main()
