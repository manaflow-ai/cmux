#!/usr/bin/env python3
"""Incident receipt replay: negative controls for missing and misleading evidence."""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/incident_receipt_replay.py"
RECEIPT = ROOT / "scripts/ci/incident-receipts/reload-relink-output.json"
spec = importlib.util.spec_from_file_location("incident_receipt_replay", SCRIPT)
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)


class ReceiptReplayTests(unittest.TestCase):
    def setUp(self):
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

    def test_pinned_receipt_is_valid(self):
        replay.validate(self.receipt)
        invalid = copy.deepcopy(self.receipt)
        invalid["history"]["bad"] = "a1234"
        with self.assertRaises(ValueError):
            replay.validate(invalid)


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


    def test_removed_detector_cannot_be_rescued_by_broad_plan(self):
        self.plan["all"] = True
        self.selection["python"] = {"*"}
        self.assertEqual(replay.route_status(self.detector, False, self.lanes, self.plan, self.selection),
                         "missing_detector")

    def test_missing_or_wrong_registry_lane_cannot_be_rescued_by_wildcard(self):
        self.selection["python"] = {"*"}
        self.assertEqual(replay.route_status(self.detector, True, {}, self.plan, self.selection), "unregistered")
        self.assertEqual(replay.route_status(self.detector, True, {self.path: "manual"}, self.plan, self.selection),
                         "wrong_lane")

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
