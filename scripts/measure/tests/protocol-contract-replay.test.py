#!/usr/bin/env python3
"""Unit test for scripts/measure/protocol_contract_replay.py: step parsing, row selection and the verdict."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("pcr", ROOT / "scripts/measure/protocol_contract_replay.py")
pcr = importlib.util.module_from_spec(spec)
sys.modules["pcr"] = pcr
spec.loader.exec_module(pcr)

WORKFLOW = """
jobs:
  contract:
    steps:
      - uses: actions/checkout@v6
      - name: Detect SDK package inputs
        run: echo routing
      - name: Install workflow guard dependencies
        run: pip install pyyaml
      - name: Test SDK publishing workflow guards
        run: python3 tests/test_tui_publish_workflow_security.py -v
      - name: Test deterministic SDK generator
        env:
          PYTHONPATH: cmux-tui/bindings
          EVENT: ${{ github.event_name }}
        run: python3 -m unittest discover -s cmux-tui/bindings/codegen/tests
  packages:
    steps:
      - name: other job
        run: echo no
"""


class Test(unittest.TestCase):
    def test_steps_leave_out_setup_and_other_jobs(self):
        steps = pcr.contract_steps(WORKFLOW)
        self.assertEqual([s[0] for s in steps],
                         ["Test SDK publishing workflow guards", "Test deterministic SDK generator"])
        self.assertEqual(steps[1][2], {"PYTHONPATH": "cmux-tui/bindings"})
        self.assertEqual(steps[1][3], ".")

    def test_rows_for_check(self):
        now = {"base_red_rate": {"rows": [
            {"pr": 1, "checks": ["cmux-next post-merge batch / cmux-tui-sdks / protocol contract"]},
            {"pr": 2, "checks": ["cmux-next post-merge batch / web / webviews-typecheck"]},
            {"pr": 3, "checks": []},
        ]}}
        self.assertEqual([r["pr"] for r in pcr.rows_for_check(now)], [1])

    def test_other_job_and_working_directory(self):
        wf = """
jobs:
  api-compat:
    steps:
      - name: Cap cargo jobs at this runner's memory
        run: echo cap
      - name: Protocol changes need compat rules
        working-directory: cmux-tui
        run: cargo run -p cmux-api-compat
"""
        self.assertEqual(pcr.contract_steps(wf, "api-compat"),
                         [("Protocol changes need compat rules", "cargo run -p cmux-api-compat", {}, "cmux-tui")])
        self.assertEqual(pcr.contract_steps(wf), [])

    def test_rows_for_other_check_match_the_suffix(self):
        now = {"base_red_rate": {"rows": [
            {"pr": 1, "checks": ["cmux-next post-merge batch / cmux-tui-spec / api-compat"]},
            {"pr": 2, "checks": ["cmux-next post-merge batch / cmux-tui-spec / api-compat-extra"]},
        ]}}
        self.assertEqual([r["pr"] for r in pcr.rows_for_check(now, "cmux-tui-spec / api-compat")], [1])

    def test_run_step_closes_stdin_and_kills_the_group_at_its_timeout(self):
        import os, time
        cwd = Path(os.getcwd())
        # `bash -s` reads its script from stdin: with ours inherited it would wait for the timeout.
        start = time.monotonic()
        self.assertEqual(pcr.run_step("bash -s; echo done", cwd, dict(os.environ), 20), (0, "done\n"))
        self.assertLess(time.monotonic() - start, 10)
        start = time.monotonic()
        rc, _ = pcr.run_step("sleep 30 & sleep 30; wait", cwd, dict(os.environ), 1)
        self.assertEqual(rc, 124)
        self.assertLess(time.monotonic() - start, 10)

    def test_judge_needs_a_new_failure(self):
        a, b = {"t1"}, {"t2"}
        self.assertEqual(pcr.judge({"s1": a, "s2": b}, {"s1": a}), ("caught", ["s2"]))
        self.assertEqual(pcr.judge({"s1": a | b}, {"s1": a}), ("caught_on_red", ["s1: t2"]))
        self.assertEqual(pcr.judge({"s1": a}, {"s1": a}), ("not_caught", []))
        self.assertEqual(pcr.judge({}, {}), ("not_caught", []))

    def test_failing_tests_reads_unittest_lines(self):
        out = "ok\nFAIL: unittest.case.FunctionTestCase (test_a)\nERROR: test_b (m.C)\nRan 3 tests\n"
        self.assertEqual(pcr.failing_tests(out),
                         {"FAIL: unittest.case.FunctionTestCase (test_a)", "ERROR: test_b (m.C)"})

if __name__ == "__main__":
    unittest.main()
