#!/usr/bin/env python3
"""Changed-test CI evidence adapter: reject misleading execution receipts."""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RECEIPT = ROOT / "scripts/ci/incident-receipts/reload-relink-output.json"


def load_script(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts/ci" / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


adapter = load_script("incident_receipt_observation")
replay = load_script("incident_receipt_replay")


class ObservationTests(unittest.TestCase):
    def setUp(self):
        self.detector = json.loads(RECEIPT.read_text())["detector"]
        self.head = "a" * 40
        self.base = "b" * 40
        self.blob = "c" * 40
        self.lane = "linux-guard"
        self.url = "https://github.com/manaflow-ai/cmux/actions/runs/1/job/2"
        self.row = {
            "schema": 1,
            "path": self.detector["path"],
            "checkout_at_start": self.head,
            "checkout_at_end": self.head,
            "comparison_base": self.base,
            "test_blob_at_start": self.blob,
            "test_blob_at_end": self.blob,
            "reported_tests": 3,
            "reported_skips": 0,
            "verdict": "file_passed",
        }

    def adapt(self, row=None, lane=None):
        return adapter.observation(self.detector, self.row if row is None else row,
                                   self.head, self.base, self.blob,
                                   self.lane if lane is None else lane, self.url)

    def assert_incomplete(self, status, **changes):
        result = self.adapt({**self.row, **changes})
        self.assertEqual(result["evidence_status"], status)
        self.assertEqual(result["result"], "inconclusive")
        self.assertEqual(replay.execution_status(self.detector, self.head, self.blob, result),
                         "inconclusive")

    def test_pass_is_compatible_with_existing_replay(self):
        result = self.adapt()
        self.assertEqual(result["evidence_status"], "reported_file_pass")
        self.assertEqual(result["detector_blob"], self.blob)
        self.assertEqual(replay.execution_status(self.detector, self.head, self.blob, result),
                         "reported_pass")

    def test_legacy_receipt_never_substitutes_expected_blob_for_observation(self):
        legacy = copy.deepcopy(self.row)
        del legacy["test_blob_at_start"], legacy["test_blob_at_end"]
        result = self.adapt(legacy)
        self.assertEqual(result["evidence_status"], "detector_blob_unobserved")
        self.assertEqual(result["result"], "inconclusive")
        self.assertNotIn("detector_blob", result)

    def test_mismatch_or_mutation_of_detector_bytes(self):
        self.assert_incomplete("detector_blob_unobserved", test_blob_at_end=None)
        self.assert_incomplete("detector_blob_changed", test_blob_at_end="d" * 40)
        self.assert_incomplete("wrong_detector_blob", test_blob_at_start="d" * 40,
                               test_blob_at_end="d" * 40)

    def test_mismatched_checkout_and_base(self):
        self.assert_incomplete("checkout_unobserved", checkout_at_start=None)
        self.assert_incomplete("checkout_changed", checkout_at_end="d" * 40)
        self.assert_incomplete("wrong_checkout", checkout_at_start="d" * 40,
                               checkout_at_end="d" * 40)
        self.assert_incomplete("wrong_or_unknown_comparison_base", comparison_base=None)

    def test_other_detector_or_unsupported_schema(self):
        self.assert_incomplete("wrong_detector_path", path="tests/test_other.py")
        self.assert_incomplete("unsupported_schema", schema=True)
        self.assertEqual(self.adapt(lane="manual")["evidence_status"], "wrong_lane")

    def test_skipped_and_empty_test_execution_are_incomplete(self):
        self.assert_incomplete("tests_skipped", reported_skips=1)
        self.assert_incomplete("insufficient_test_count", reported_tests=0)
        self.assert_incomplete("invalid_or_unknown_counts", reported_tests=True)
        self.assert_incomplete("invalid_or_unknown_counts", reported_skips=None)
        self.assert_incomplete("invalid_or_unknown_counts", reported_skips=4)

    def test_failed_and_base_red_stay_failed(self):
        for verdict in ("failed", "base_red"):
            with self.subTest(verdict=verdict):
                result = self.adapt({**self.row, "verdict": verdict})
                self.assertEqual(result["evidence_status"], verdict)
                self.assertEqual(replay.execution_status(self.detector, self.head, self.blob, result),
                                 "reported_fail")
        self.assert_incomplete("unknown_file_verdict", verdict="skipped")

    def test_tree_blob_lookup_is_pinned_to_requested_checkout(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def git(*args):
                return subprocess.check_output(["git", "-C", tmp, *args], text=True).strip()

            git("init", "-q")
            git("config", "user.email", "fixture@example.invalid")
            git("config", "user.name", "Fixture")
            path = root / self.detector["path"]
            path.parent.mkdir(parents=True)
            path.write_text("original\n")
            git("add", self.detector["path"])
            git("commit", "-qm", "initial fixture")
            checkout = git("rev-parse", "HEAD")
            expected = git("rev-parse", f"{checkout}:{self.detector['path']}")
            path.write_text("overlay\n")
            self.assertEqual(adapter.expected_detector_blob(root, checkout, self.detector["path"]),
                             expected)
            self.assertNotEqual(expected, git("hash-object", self.detector["path"]))


if __name__ == "__main__":
    unittest.main()
