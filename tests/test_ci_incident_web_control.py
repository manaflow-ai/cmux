#!/usr/bin/env python3
"""Historical Webviews controls: exact named outcomes and disposable replay."""
import copy
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/incident_web_control.py"
spec = importlib.util.spec_from_file_location("incident_web_control", SCRIPT)
control = importlib.util.module_from_spec(spec)
spec.loader.exec_module(control)

SOURCE = "webviews/src/component.tsx"
DETECTOR = "webviews/test/component.test.tsx"
NAMES = ["idle clears", "working clears"]


def report(path, names=NAMES, failures=None):
    root = ET.Element("testsuites")
    suite = ET.SubElement(root, "testsuite")
    for name in names:
        case = ET.SubElement(suite, "testcase", name=name)
        if failures:
            tag, kind = failures
            ET.SubElement(case, tag, type=kind)
    ET.ElementTree(root).write(path, encoding="utf-8")


class WebControlTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "repo"
        self.root.mkdir()
        self.git("init", "-q")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "user.name", "Fixture")
        files = {SOURCE: "fixed binding\n", DETECTOR: "historical test\n",
                 control.LOCK: "locked\n", ".gitignore": "webviews/node_modules/\n"}
        for name, contents in files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(contents)
        (self.root / "webviews/node_modules").mkdir()
        self.git("add", ".")
        self.git("commit", "-qm", "historical fixture")
        revision = self.git("rev-parse", "HEAD").strip()
        self.receipt = {"id": "fixture", "history": {
            "control_source_blob": self.git("rev-parse", f"HEAD:{SOURCE}").strip(),
            "control_detector_blob": self.git("rev-parse", f"HEAD:{DETECTOR}").strip(),
        }, "detector": {"path": DETECTOR, "cwd": "webviews", "red_tests": NAMES,
                         "command": ["bun", "test", "./test/component.test.tsx"]},
            "negative_control": {"revision": revision, "path": SOURCE, "from": "fixed", "to": "broken"}}
        self.calls = []

    def git(self, *args):
        return control.git(self.root, *args)

    def fake_bun(self, argv, **kwargs):
        self.assertEqual(kwargs["cwd"], self.root / "webviews")
        self.assertEqual(argv[:3], ["bun", "test", "./test/component.test.tsx"])
        path = Path(argv[-1].split("=", 1)[1])
        is_red = (self.root / SOURCE).read_text().startswith("broken")
        self.calls.append(is_red)
        report(path, failures=("failure", "AssertionError") if is_red else None)
        return subprocess.CompletedProcess(argv, int(is_red))

    def run_control(self, execute=None, receipt=None):
        return control.run_control(self.root, self.receipt if receipt is None else receipt,
                                   "bun", "fixture", execute or self.fake_bun, 10)

    def test_red_green_runs_same_detector_and_restores_source(self):
        result = self.run_control()
        self.assertEqual(result["status"], "verified_historical_control")
        self.assertEqual(self.calls, [True, False])
        self.assertEqual(result["detector_blob"], self.receipt["history"]["control_detector_blob"])
        self.assertEqual(self.git("status", "--porcelain=v1"), "")

    def test_timeout_is_inconclusive_and_restores_source(self):
        def execute(argv, **kwargs):
            if (self.root / SOURCE).read_text().startswith("broken"):
                raise subprocess.TimeoutExpired(argv, 10)
            return self.fake_bun(argv, **kwargs)
        result = self.run_control(execute)
        self.assertEqual(result["status"], "inconclusive")
        self.assertEqual(result["legs"]["red"]["reason"], "TimeoutExpired")
        self.assertEqual(self.git("status", "--porcelain=v1"), "")

    def test_stale_identity_and_dirty_checkout_rejected_before_execution(self):
        invalid = copy.deepcopy(self.receipt)
        invalid["history"]["control_detector_blob"] = "0" * 40
        with self.assertRaises(ValueError):
            self.run_control(receipt=invalid)
        (self.root / SOURCE).write_text("dirty\n")
        with self.assertRaises(ValueError):
            self.run_control()
        self.assertEqual(self.calls, [])
        self.assertEqual((self.root / SOURCE).read_text(), "dirty\n")

    def test_other_tracked_mutation_is_not_certified(self):
        def execute(argv, **kwargs):
            result = self.fake_bun(argv, **kwargs)
            (self.root / DETECTOR).write_text("changed test\n")
            return result
        with self.assertRaises(ValueError):
            self.run_control(execute)
        self.assertEqual((self.root / SOURCE).read_text(), "fixed binding\n")
        self.assertEqual(self.calls, [True])

    def test_surviving_control_is_a_gap(self):
        def execute(argv, **kwargs):
            report(Path(argv[-1].split("=", 1)[1]))
            return subprocess.CompletedProcess(argv, 0)
        self.assertEqual(self.run_control(execute)["status"], "oracle_mismatch")

    def test_report_rejects_wrong_cases_and_non_assertion_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.xml"
            for names, failures in (([NAMES[0], NAMES[0]], ("failure", "AssertionError")),
                                    ([NAMES[0]], ("failure", "AssertionError")),
                                    (NAMES, ("failure", "TimeoutError")),
                                    (NAMES, ("error", "AssertionError")),
                                    (NAMES, ("skipped", ""))):
                with self.subTest(names=names, failures=failures):
                    report(path, names, failures)
                    self.assertEqual(control.inspect_report(path, NAMES, 1, True)["status"], "inconclusive")
            report(path)
            self.assertEqual(control.inspect_report(path, NAMES, 1, False)["status"], "inconclusive")
            path.write_text('<!DOCTYPE testsuites [<!ENTITY x "unsafe">]><testsuites/>')
            self.assertEqual(control.inspect_report(path, NAMES, 0, False)["status"], "inconclusive")


if __name__ == "__main__":
    unittest.main()
