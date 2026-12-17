#!/usr/bin/env python3
"""A red CmuxMobileKit simulator run passes only when every failed test is quarantined.

test-category: guard why=six kit timing tests red cmux#84373's ios job on a slow runner (job 153800253740) without
coming from its diff; quarantine.json's `ios-kit:` entries let them report without gating, and nothing else may pass

scripts/cmux-next/kit_quarantine.py reads scripts/cmux-next/quarantine.json and the run's xcresulttool tree. This
checks that a quarantined failure passes and is named, that any other failure, no failure, a skipped or missing
measured test, an expired entry or a missing field gates, that every real kit entry is complete, and that the ios-kit
step calls it.

    python3 tests/test_cmux_next_kit_quarantine.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/kit_quarantine.py"

spec = importlib.util.spec_from_file_location("kit_quarantine", SCRIPT)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def entry(name: str, **extra) -> dict:
    return {"name": "ios-kit:" + name, "owner": "lane", "bead": "b", "since": "2026-12-16", "expires": "2999-01-01",
            "note": "why", **extra}


def tree(*results: tuple[str, str, str]) -> dict:
    """A tree of (target, suite, result) cases, each named test()."""
    bundles: dict[str, list] = {}
    for target, suite, result in results:
        bundles.setdefault(target, []).append({"nodeType": "Test Suite", "name": suite, "children": [
            {"nodeType": "Test Case", "name": "test()", "nodeIdentifier": f"{suite}/test()", "result": result,
             "children": [{"nodeType": "Failure Message", "name": "late"}] if result == "Failed" else []}]})
    return {"testNodes": [{"nodeType": "Test Plan", "name": "CmuxMobileKit", "children": [
        {"nodeType": "Unit test bundle", "name": target, "children": suites} for target, suites in bundles.items()]}]}


class VerdictTest(unittest.TestCase):
    def test_a_quarantined_failure_passes_and_is_named(self) -> None:
        lines: list[str] = []
        self.assertTrue(mod.verdict(tree(("A", "S", "Failed"), ("A", "T", "Passed")), ["A/S/test()"], say=lines.append))
        self.assertEqual(lines, ["QUARANTINED-FAIL A/S/test() (scripts/cmux-next/quarantine.json: it reports, "
                                 "it does not gate)"])

    def test_another_failure_beside_it_gates(self) -> None:
        lines: list[str] = []
        self.assertFalse(mod.verdict(tree(("A", "S", "Failed"), ("A", "T", "Failed")), ["A/S/test()"],
                                     say=lines.append))
        self.assertIn("FAIL A/T/test()", lines)

    def test_no_failure_is_never_a_pass(self) -> None:
        # A red run with no failed test (a build error, a crash before the tests) stays red.
        self.assertFalse(mod.verdict(tree(("A", "S", "Passed")), ["A/S/test()"], say=lambda _: None))
        self.assertFalse(mod.verdict(None, ["A/S/test()"], say=lambda _: None))

    def test_a_skipped_measured_test_gates(self) -> None:
        both = tree(("A", "S", "Failed"), ("A", "T", "Skipped"))
        self.assertTrue(mod.verdict(both, ["A/S/test()"], say=lambda _: None))
        self.assertFalse(mod.verdict(both, ["A/S/test()"], no_skipped=True, say=lambda _: None))

    def test_a_measured_test_that_never_ran_gates(self) -> None:
        red = tree(("A", "S", "Failed"))
        self.assertTrue(mod.verdict(red, ["A/S/test()"], expect=["-only-testing:A/S/test()"], say=lambda _: None))
        self.assertFalse(mod.verdict(red, ["A/S/test()"], expect=["-only-testing:A/S/test()", "A/Gone/test()"],
                                     say=lambda _: None))

    def test_a_suite_entry_holds_its_tests_and_a_prefix_name_does_not(self) -> None:
        self.assertTrue(mod.held_by("A/Suite/test()", "A/Suite"))
        self.assertFalse(mod.held_by("A/SuiteTwo/test()", "A/Suite"))
        self.assertTrue(mod.held_by("A/S/f(_:)", "A/S/f(_:)"))


class ListTest(unittest.TestCase):
    def test_an_expired_or_incomplete_entry_gates_again(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            listed = Path(tmp) / "quarantine.json"
            listed.write_text(json.dumps({"entries": [
                entry("A/S/old()", expires="2026-12-01"), entry("A/S/nobody()", owner=""),
                entry("A/S/kept()", expires="2026-12-16"), {"name": "CmuxNextFilesTests", "owner": "lane"}]}))
            self.assertEqual(mod.quarantined(listed, today="2026-12-16"), ["A/S/kept()"])

    def test_every_kit_entry_in_the_real_list_is_complete(self) -> None:
        for item in json.loads(mod.QUARANTINE.read_text()).get("entries", []):
            if item["name"].startswith(mod.KIT):
                for key in mod.REQUIRED:
                    self.assertTrue(item.get(key), f"{item['name']}: {key} is required")


class CommandTest(unittest.TestCase):
    def held(self, listed: list[dict], given: dict, *flags: str) -> int:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "quarantine.json"
            path.write_text(json.dumps({"entries": listed}))
            return subprocess.run([sys.executable, "-I", str(SCRIPT), "held", *flags], input=json.dumps(given),
                                  capture_output=True, text=True,
                                  env=dict(os.environ, CMUX_KIT_QUARANTINE=str(path))).returncode

    def test_the_held_command(self) -> None:
        red = tree(("CmuxMobileLiveTests", "FeedWebEngineBoundTests", "Failed"))
        self.assertEqual(self.held([entry("CmuxMobileLiveTests/FeedWebEngineBoundTests/test()")], red), 0)
        self.assertEqual(self.held([], red), 1)
        self.assertEqual(self.held([entry("CmuxMobileLiveTests/FeedWebEngineBoundTests/test()")],
                                   tree(("CmuxMobileLiveTests", "FeedWebEngineBoundTests", "Passed"))), 1)
        self.assertEqual(self.held([entry("CmuxMobileLiveTests/FeedWebEngineBoundTests/test()")], red,
                                   "--no-skipped", "--expect", "-only-testing:CmuxMobileLiveTests/Gone/test()"), 1)


class StepTest(unittest.TestCase):
    def test_the_ios_kit_step_asks_it_for_both_runs_and_routes_on_the_list(self) -> None:
        text = (ROOT / "ci/steps.toml").read_text()
        step = text.split("[step.ios-kit]", 1)[1].split("\n[step.", 1)[0]
        self.assertIn('"scripts/cmux-next/kit_quarantine.py"', step)
        self.assertIn('"scripts/cmux-next/quarantine.json"', step)
        self.assertEqual(step.count("scripts/cmux-next/kit_quarantine.py held"), 2, step)
        self.assertIn("kit_quarantine.py held --no-skipped --expect", step)


if __name__ == "__main__":
    unittest.main()
