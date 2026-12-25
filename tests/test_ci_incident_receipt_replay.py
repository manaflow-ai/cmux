#!/usr/bin/env python3
"""Incident receipt replay: negative controls for missing and misleading evidence."""
from __future__ import annotations

import copy
import functools
import importlib.util
import json
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/incident_receipt_replay.py"
RECEIPT = ROOT / "scripts/ci/incident-receipts/reload-relink-output.json"
spec = importlib.util.spec_from_file_location("incident_receipt_replay", SCRIPT)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class ReceiptReplayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is ReceiptReplayTests:
            _run_cases_in_fork_pool(cls)

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.receipt = json.loads(RECEIPT.read_text())
        self.detector = self.receipt["detector"]
        self.path = self.detector["path"]
        self.head = "a" * 40
        self.blob = "b" * 40
        self.lanes = {self.path: "linux-guard"}
        self.plan = {"all": False, "not_run": []}
        self.selection = {"python": {self.path}}
        self.observation = {
            "detector_id": self.detector["id"],
            "head": self.head, "detector_blob": self.blob,
            "lane": "linux-guard", "result": "pass",
            "url": "https://github.com/manaflow-ai/cmux/actions/runs/1/job/2",
        }

    @_fork_case
    def test_pinned_receipt_is_valid(self):
        replay.validate(self.receipt)
        invalid = copy.deepcopy(self.receipt)
        invalid["history"]["bad"] = "a1234"
        with self.assertRaises(ValueError):
            replay.validate(invalid)


    @_fork_case
    def test_web_receipts_are_pinned_and_reproduce_named_tests(self):
        cases = (
            "composer-clear-compiled",
            "transcript-duplicate-worked-row",
        )
        for case in cases:
            with self.subTest(case=case):
                receipt = json.loads((RECEIPT.parent / (case + ".json")).read_text())
                replay.validate(receipt)
                detector = receipt["detector"]
                self.assertEqual(detector["kind"], "web")
                self.assertEqual(len(detector["red_tests"]), 2)
                invalid = copy.deepcopy(receipt)
                invalid["negative_control"]["revision"] = "f" * 40
                with self.assertRaises(ValueError):
                    replay.validate(invalid)
                invalid = copy.deepcopy(receipt)
                invalid["detector"]["command"] = ["bun", "test"]
                with self.assertRaises(ValueError):
                    replay.validate(invalid)

    @_fork_case
    def test_web_route_requires_tracked_file_and_actual_web_unit(self):
        receipt = json.loads((RECEIPT.parent / "composer-clear-compiled.json").read_text())
        detector = receipt["detector"]
        path = detector["path"]
        relative = path[len("webviews/"):]

        class Planner:
            def __init__(self):
                self.files = [relative]
                self.browser = False

            def web_tests(self, root):
                return self.files

            def is_browser_test(self, root, test):
                return self.browser

        planner = Planner()
        plan = {"all": True, "not_run": []}
        def status(selection, present=True):
            return replay.route_status(detector, present,
                                       replay.detector_lanes(ROOT, detector, planner),
                                       plan, selection)
        self.assertEqual(status({"web": {relative}}), "selected")
        self.assertEqual(status({"web": {"*"}}), "selected")
        self.assertEqual(status({"python": {"*"}}), "not_selected")
        self.assertEqual(status({"web": {path}}), "not_selected")
        self.assertEqual(status({"web": {"*"}}, False), "missing_detector")
        plan["not_run"] = [{"what": relative, "why": "excluded"}]
        self.assertEqual(status({"web": {"*"}}), "not_selected")
        plan["not_run"] = []
        planner.browser = True
        self.assertEqual(status({"web": {"*"}}), "wrong_lane")
        planner.browser = False
        planner.files = []
        self.assertEqual(status({"web": {"*"}}), "unregistered")

    @_fork_case
    def test_web_control_checks_exact_blobs_without_claiming_execution(self):
        receipt = json.loads((RECEIPT.parent / "composer-clear-compiled.json").read_text())
        history, detector, control = receipt["history"], receipt["detector"], receipt["negative_control"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def git(*args):
                return subprocess.check_output(["git", "-C", str(root), *args],
                                               stderr=subprocess.STDOUT).decode().strip()
            git("init", "-q")
            git("config", "user.email", "fixture@example.invalid")
            git("config", "user.name", "Fixture")
            source = root / history["source_path"]
            source.parent.mkdir(parents=True)
            source.write_text(control["to"] + "\n")
            git("add", ".")
            git("commit", "-qm", "bad")
            history["bad"] = git("rev-parse", "HEAD")
            history["bad_source_blob"] = git("rev-parse", f"HEAD:{history['source_path']}")
            source.write_text(control["from"] + "\n")
            test = root / detector["path"]
            test.parent.mkdir(parents=True)
            test.write_text("// a fixture, never executed\n")
            git("add", ".")
            git("commit", "-qm", "good")
            history["good"] = git("rev-parse", "HEAD")
            history["good_source_blob"] = git("rev-parse", f"HEAD:{history['source_path']}")
            history["detector_revision"] = control["revision"] = history["good"]
            history["control_source_blob"] = history["good_source_blob"]
            history["control_detector_blob"] = git("rev-parse", f"HEAD:{detector['path']}")
            report = replay.historical_replay(root, receipt, history["good"])
            self.assertEqual(report["status"], "unsupported", report)
            self.assertEqual(report["control_source"], "confirmed")
            self.assertEqual(replay.overall("selected", "confirmed", report["status"], "reported_pass"),
                             "incomplete")
            history["control_detector_blob"] = "a" * 40
            self.assertEqual(replay.web_control_evidence(root, receipt)["status"], "source_identity_mismatch")
            history["control_detector_blob"] = git("rev-parse", f"HEAD:{detector['path']}")
            control["from"] = "missing unique anchor"
            self.assertEqual(replay.web_control_evidence(root, receipt)["status"], "oracle_mismatch")


    @_fork_case
    def test_removed_detector_cannot_be_rescued_by_broad_plan(self):
        self.plan["all"] = True
        self.selection["python"] = {"*"}
        self.assertEqual(replay.route_status(self.detector, False, self.lanes, self.plan, self.selection),
                         "missing_detector")

    @_fork_case
    def test_missing_or_wrong_registry_lane_cannot_be_rescued_by_wildcard(self):
        self.selection["python"] = {"*"}
        self.assertEqual(replay.route_status(self.detector, True, {}, self.plan, self.selection), "unregistered")
        self.assertEqual(replay.route_status(self.detector, True, {self.path: "manual"}, self.plan, self.selection),
                         "wrong_lane")

    @_fork_case
    def test_plan_must_select_detector_and_not_exclude_it(self):
        self.assertEqual(replay.route_status(self.detector, True, self.lanes, self.plan, self.selection), "selected")
        self.plan["not_run"] = [{"what": self.path, "why": "excluded"}]
        self.assertEqual(replay.route_status(self.detector, True, self.lanes, self.plan, self.selection),
                         "not_selected")
        self.plan["not_run"] = []
        self.plan["all"] = True
        self.selection["python"] = set()
        self.assertEqual(replay.route_status(self.detector, True, self.lanes, self.plan, self.selection),
                         "not_selected")
        self.assertEqual(replay.route_status(self.detector, True, self.lanes, None, None), "unknown")

    @_fork_case
    def test_ci_execution_is_separate_from_selection(self):
        self.assertEqual(replay.execution_status(self.detector, self.head, self.blob, None), "unobserved")
        self.assertEqual(replay.execution_status(self.detector, self.head, self.blob, self.observation), "reported_pass")
        for field, value, expected in (
            ("result", "skipped", "skipped"),
            ("result", "cancelled", "cancelled"),
            ("result", "fail", "reported_fail"),
            ("result", "success", "inconclusive"),
            ("head", "c" * 40, "wrong_head"),
            ("detector_blob", "c" * 40, "wrong_detector_blob"),
            ("detector_id", "other/v1", "wrong_detector"),
            ("lane", "manual", "wrong_lane"),
            ("url", "", "missing_evidence"),
        ):
            with self.subTest(field=field, value=value):
                self.assertEqual(replay.execution_status(
                    self.detector, self.head, self.blob, {**self.observation, field: value}), expected)

    @_fork_case
    def test_only_complete_receipt_is_complete(self):
        complete = ("selected", "confirmed", "verified", "reported_pass")
        self.assertEqual(replay.overall(*complete), "receipt_complete")
        for fields, expected in (
            (("selected", "confirmed", "verified", "skipped"), "gap"),
            (("selected", "confirmed", "verified", "unobserved"), "incomplete"),
            (("not_selected", "confirmed", "verified", "reported_pass"), "gap"),
            (("selected", "unavailable", "verified", "reported_pass"), "incomplete"),
            (("selected", "confirmed", "oracle_mismatch", "reported_pass"), "gap"),
            (("selected", "confirmed", "unobserved", "reported_pass"), "incomplete"),
        ):
            self.assertEqual(replay.overall(*fields), expected)

    @_fork_case
    def test_red_oracle_rejects_wrong_failure_and_empty_test_run(self):
        name = self.detector["red_test"]
        red = f"FAIL: {name} (__main__.Detector)\nRan 3 tests in 0.01s\nFAILED (failures=1)\n"
        green = f"{name} (__main__.Detector) ... ok\nRan 3 tests in 0.01s\nOK\n"
        self.assertTrue(replay.judge_run(1, red, self.detector, True))
        self.assertTrue(replay.judge_run(0, green, self.detector, False))
        self.assertFalse(replay.judge_run(1, red.replace(name, "test_other"), self.detector, True))
        self.assertFalse(replay.judge_run(1, red.replace("failures=1", "errors=1"), self.detector, True))
        self.assertFalse(replay.judge_run(0, green.replace("Ran 3", "Ran 0"), self.detector, False))
        self.assertFalse(replay.judge_run(0, green + "skipped\n", self.detector, False))
        self.assertFalse(replay.judge_run(0, green, self.detector, True))

    @_fork_case
    def test_historical_adapter_runs_same_detector_on_two_pinned_blobs(self):
        # The fixture is a local Git repository; the broken "shell script" is
        # read by the test, never executed. No network or native build needed.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def git(*args):
                return subprocess.check_output(["git", "-C", str(root), *args], stderr=subprocess.STDOUT).decode().strip()
            git("init", "-q")
            git("config", "user.email", "fixture@example.invalid")
            git("config", "user.name", "Fixture")
            source = root / replay.RELOAD_SOURCE
            source.parent.mkdir()
            source.write_text("before\n")
            git("add", ".")
            git("commit", "-qm", "before")
            source.write_text("broken\n")
            git("add", ".")
            git("commit", "-qm", "bad")
            bad = git("rev-parse", "HEAD")
            bad_blob = git("rev-parse", f"HEAD:{replay.RELOAD_SOURCE}")
            source.write_text("fixed\n")
            git("add", ".")
            git("commit", "-qm", "good")
            good = git("rev-parse", "HEAD")
            good_blob = git("rev-parse", f"HEAD:{replay.RELOAD_SOURCE}")
            test = root / replay.RELOAD_TEST
            test.parent.mkdir()
            test.write_text(
                "import unittest\nfrom pathlib import Path\n"
                "class Detector(unittest.TestCase):\n"
                f"    def {self.detector['red_test']}(self):\n"
                "        self.assertEqual(Path('scripts/reload.sh').read_text(), 'fixed\\n')\n"
                "    def test_two(self): pass\n"
                "    def test_three(self): pass\n"
                "if __name__ == '__main__': unittest.main()\n"
            )
            git("add", ".")
            git("commit", "-qm", "detector")
            head = git("rev-parse", "HEAD")
            receipt = copy.deepcopy(self.receipt)
            receipt["history"].update(culprit=bad, bad=bad, good=good,
                                      bad_source_blob=bad_blob, good_source_blob=good_blob)
            self.assertEqual(replay.historical_diff(root, receipt)["status"], "confirmed")
            report = replay.historical_replay(root, receipt, head)
            self.assertEqual(report["status"], "verified", report)
            self.assertEqual([r["returncode"] for r in report["rows"]], [1, 0])
            receipt["history"]["bad_source_blob"] = "0" * 40
            self.assertEqual(replay.historical_replay(root, receipt, head)["status"], "source_identity_mismatch")
            receipt["trigger_paths"] = ["scripts/unrelated.sh"]
            self.assertEqual(replay.historical_diff(root, receipt)["status"], "trigger_mismatch")


if __name__ == "__main__":
    unittest.main()
