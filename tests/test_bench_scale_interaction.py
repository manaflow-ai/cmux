#!/usr/bin/env python3
"""scale-interaction: the registered bench's parse test, and the harness's "not measured on this build" path.

The parse test lives beside the bench (scripts/bench/tests/test_scale_interaction.py, with its real report fixture);
this file is its lane entry and runs it. It also checks the harness (scripts/cmux-next/scale-interaction-bench.py)
with no app: a build whose `debug.new_tab bench_create` has no `new_column` command gets the flow reported as not
measured, with the reason, and a comparison shows that instead of blank or zero numbers.
"""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / "scripts/cmux-next/scale-interaction-bench.py"
BENCH_TEST = ROOT / "scripts/bench/tests/test_scale_interaction.py"
BENCH = ROOT / "scripts/bench/benches/scale_interaction.py"

# What a build without the New Column hook answers to a command it does not know (2026-12-05's target said this).
OLD = ("command: one of new_workspace, new_tab, new_terminal, split_right, split_down, new_browser, link_right, "
       "github_right, diff_right, split_browser, dock_respawn, header_terminal, newtab_url")


def load(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


harness = load(HARNESS, "scale_interaction_bench")


class Answers(harness.Bench):
    """The harness's flow runner with the app's socket replaced by one fixed answer."""

    def __init__(self, error: str):  # noqa: super().__init__ needs an app; these checks read only `call`
        self.error, self.asked = error, []

    def call(self, method, params=None, timeout=60):
        self.asked.append((method, params))
        return {"error": self.error} if self.error else {}


class NotMeasuredTest(unittest.TestCase):
    def test_a_build_without_the_hook_is_not_measured_with_its_reason(self):
        bench = Answers(OLD)
        reason = bench.missing_create("new_column")
        self.assertIn("not measured on this build", reason)
        self.assertIn("no new_column command", reason)
        # The read presses nothing: it asks with no command, which the app refuses before any key.
        self.assertEqual(bench.asked, [("debug.new_tab", {"action": "bench_create", "command": "", "window": 0})])

    def test_a_build_with_the_hook_is_measured(self):
        self.assertIsNone(Answers(OLD + ", new_column, new_row").missing_create("new_column"))

    def test_an_answer_that_lists_nothing_does_not_skip_the_flow(self):
        self.assertIsNone(Answers("").missing_create("new_column"))
        self.assertIsNone(Answers("no such window").missing_create("new_column"))

    def test_a_comparison_says_not_measured_never_zero(self):
        self.assertEqual(harness.headline({"not_measured": "x"}), {"not measured on this build": "yes"})
        table = harness.compare({"phases": {"scale": {"new_column": {"not_measured": "x"}}}},
                                {"phases": {"scale": {"new_column": {"not_measured": "x"}}}})
        self.assertIn("| new_column | not measured on this build | yes | yes |", table)


def load_tests(loader, tests, pattern):  # noqa: ARG001  unittest's hook: this file's tests and the bench's own
    suite = unittest.TestSuite(loader.loadTestsFromTestCase(NotMeasuredTest))
    sys.path.insert(0, str(BENCH_TEST.parent.parent))
    suite.addTests(loader.loadTestsFromModule(load(BENCH_TEST, "test_scale_interaction")))
    return suite


if __name__ == "__main__":
    assert BENCH.is_file(), BENCH
    unittest.main()
