#!/usr/bin/env python3
"""Strict named JUnit outcomes and isolated historical-control replay boundaries."""
import copy
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/incident_webviews_control.py"
spec = importlib.util.spec_from_file_location("incident_webviews_control", SCRIPT)
control = importlib.util.module_from_spec(spec)
spec.loader.exec_module(control)
DETECTOR = {"id": "fixture/v1", "path": "webviews/test/example.test.tsx", "red_tests": ["one", "two"],
            "minimum_tests": 2, "command": ["bun", "test", "./test/example.test.tsx"]}
SOURCE = "webviews/src/example.tsx"
GOOD = b"const fixed = true;\n"
BAD = b"const fixed = false;\n"


def junit(names=("one", "two"), problem=None, file="test/example.test.tsx"):
    root = ET.Element("testsuites")
    suite = ET.SubElement(root, "testsuite", file=file)
    for name in names:
        case = ET.SubElement(suite, "testcase", name=name)
        if problem:
            tag, kind = problem
            ET.SubElement(case, tag, type=kind)
    return ET.tostring(root)


class OracleTests(unittest.TestCase):
    def setUp(self):
        self.cwd = Path("/tmp/isolated-fixture/webviews")

    def judge(self, data, code=0, red=False):
        return control.judge_junit(data, code, DETECTOR, self.cwd, red)["matched"]

    def test_named_green_and_red(self):
        self.assertTrue(self.judge(junit()))
        self.assertTrue(self.judge(junit(problem=("failure", "AssertionError")), 1, True))
        self.assertFalse(self.judge(junit(), 1, True))
        self.assertFalse(self.judge(junit(problem=("failure", "AssertionError")), 0, True))

    def test_wrong_file_missing_duplicate_and_unexpected_names(self):
        for data in (junit(file="test/other.test.tsx"), junit(names=("one",)),
                     junit(names=("one", "one")), junit(names=("one", "two", "extra")), junit(names=())):
            self.assertFalse(self.judge(data))
        self.assertTrue(self.judge(junit(file=str(self.cwd / "test/example.test.tsx"))))

    def test_timeout_skip_import_failure_and_unreadable_reports(self):
        for problem in (("failure", "TimeoutError"), ("error", "ImportError"), ("skipped", "")):
            self.assertFalse(self.judge(junit(problem=problem), 1, True))
        for data in (b"", b"broken XML", b"<!DOCTYPE x><testsuites/>", b"x" * (control.MAX_REPORT + 1)):
            self.assertFalse(self.judge(data, 1, True))
        bad = ET.fromstring(junit(problem=("failure", "AssertionError")))
        ET.SubElement(bad.find("testsuite"), "error", type="ImportError")
        self.assertFalse(self.judge(ET.tostring(bad), 1, True))


class ReplayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.git("init", "-q")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "user.name", "Fixture")
        for relative, data in ((SOURCE, GOOD), (DETECTOR["path"], b"test fixture\n"),
                               (control.LOCK, b"lock fixture\n"), (".gitignore", b"node_modules/\n")):
            path = self.root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        (self.root / "webviews/node_modules").mkdir()
        self.git("add", ".")
        self.git("commit", "-qm", "fixture")
        rev = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "--detach", rev)
        self.receipt = {"id": "fixture", "detector": copy.deepcopy(DETECTOR),
                        "history": {"control_source_blob": self.git("rev-parse", f"HEAD:{SOURCE}"),
                                    "control_detector_blob": self.git("rev-parse", f"HEAD:{DETECTOR['path']}")},
                        "negative_control": {"revision": rev, "path": SOURCE,
                                             "from": GOOD.decode(), "to": BAD.decode()}}
        self.calls = []

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args], text=True).strip()

    def phase(self, root, detector, red):
        self.calls.append(red)
        self.assertEqual((root / SOURCE).read_bytes(), BAD if red else GOOD)
        return control.judge_junit(junit(problem=("failure", "AssertionError") if red else None),
                                   int(red), detector, root / "webviews", red)

    def test_three_phases_restore_exact_bytes(self):
        result = control.run_control(self.root, self.receipt, self.phase)
        self.assertEqual(result["status"], "verified_negative_control", result)
        self.assertEqual(self.calls, [False, True, False])
        self.assertEqual(result["mutated_source_blob"], control.blob(BAD))
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_red_that_passes_never_verifies_and_still_restores(self):
        def phase(root, detector, red):
            observed = self.phase(root, detector, red)
            return {**observed, "matched": not red}
        result = control.run_control(self.root, self.receipt, phase)
        self.assertEqual(result["status"], "incomplete")
        self.assertEqual(self.calls, [False, True, False])
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_mutated_detector_is_rejected_and_source_restored(self):
        def phase(root, detector, red):
            observed = self.phase(root, detector, red)
            if red:
                (root / detector["path"]).write_bytes(b"different detector\n")
            return observed
        result = control.run_control(self.root, self.receipt, phase)
        self.assertEqual(result["status"], "incomplete")
        self.assertEqual((self.root / SOURCE).read_bytes(), GOOD)
        self.assertEqual((self.root / DETECTOR["path"]).read_bytes(), b"different detector\n")

    def test_dirty_or_wrong_revision_never_runs(self):
        (self.root / SOURCE).write_bytes(BAD)
        with self.assertRaises(ValueError):
            control.run_control(self.root, self.receipt, self.phase)
        (self.root / SOURCE).write_bytes(GOOD)
        self.receipt["negative_control"]["revision"] = "0" * 40
        with self.assertRaises(subprocess.CalledProcessError):
            control.run_control(self.root, self.receipt, self.phase)
        self.assertEqual(self.calls, [])

    def test_initial_green_failure_stops_before_mutation(self):
        def phase(root, detector, red):
            self.calls.append(red)
            return {"matched": False, "reason": "missing prerequisite"}
        result = control.run_control(self.root, self.receipt, phase)
        self.assertEqual(result["reason"], "initial_green_failed")
        self.assertEqual(self.calls, [False])
        self.assertEqual(self.git("status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main()
