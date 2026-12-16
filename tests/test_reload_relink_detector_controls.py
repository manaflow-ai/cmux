#!/usr/bin/env python3
"""Prove the current reload detector rejects the old stream-loss behavior.

Read the entire current scripts/reload.sh and tests/test_reload_relink_keeps_output.py.
Only the detector runs in a private scratch tree; the full reload script is never
executed. The source mutation is a controlled reproduction, not a historical tree.
"""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = "scripts/reload.sh"
DETECTOR = "tests/test_reload_relink_keeps_output.py"
ANCHOR = b"        exec 1>&3 2>&4 3>&- 4>&-\n"
EXPECTED_RED = "test_every_self_exec_hands_the_callers_streams_back"


def blob(data: bytes) -> str:
    digest = hashlib.sha1(usedforsecurity=False)
    digest.update(f"blob {len(data)}\0".encode("ascii"))
    digest.update(data)
    return digest.hexdigest()


class RelinkDetectorControls(unittest.TestCase):
    def test_current_detector_rejects_all_four_stream_loss_controls(self):
        source = (ROOT / SOURCE).read_bytes()
        detector = (ROOT / DETECTOR).read_bytes()
        self.assertEqual(source.count(ANCHOR), 1, "review the relink control after source changes")
        variants = {
            "repaired": ANCHOR,
            "deleted": b"",
            "commented": b"        # " + ANCHOR.strip() + b"\n",
            "quoted_noop": b'        : "' + ANCHOR.strip() + b'"\n',
            "overwritten": ANCHOR + b'        exec >>"$log" 2>&1\n',
        }
        for name, replacement in variants.items():
            with self.subTest(control=name), tempfile.TemporaryDirectory(prefix="reload-detector-control-") as tmp:
                scratch = Path(tmp)
                candidate = source.replace(ANCHOR, replacement, 1)
                for path, data in ((SOURCE, candidate), (DETECTOR, detector)):
                    target = scratch / path
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(data)
                result = subprocess.run([sys.executable, DETECTOR, "-v"], cwd=scratch,
                                        text=True, capture_output=True, timeout=30)
                output = result.stdout + "\n" + result.stderr
                count = re.search(r"^Ran (\d+) tests? in ", output, re.MULTILINE)
                red = name != "repaired"
                expected_failure = bool(re.search(r"^FAIL: " + EXPECTED_RED + r" \(", output, re.MULTILINE))
                print("reload-relink-control: " + json.dumps({
                    "control": name, "source_blob": blob(source), "candidate_blob": blob(candidate),
                    "detector_blob": blob(detector), "exit_code": result.returncode,
                    "reported_tests": int(count[1]) if count else None,
                    "expected_failure_named": expected_failure,
                }, sort_keys=True), flush=True)
                self.assertIsNotNone(count, output)
                self.assertGreaterEqual(int(count[1]), 5, output)
                self.assertNotRegex(output, r"(?i)\b(skipped|expected failure|unexpected success)")
                for case in ("test_the_relinked_failure_report_reaches_the_caller",
                             "test_without_hand_back_the_failure_report_is_lost"):
                    self.assertRegex(output, r"(?m)^" + case + r" \(.*\) \.\.\. ok$", output)
                self.assertEqual(result.returncode, 1 if red else 0, output)
                self.assertEqual(expected_failure, red, output)
                if red:
                    self.assertIn("re-execs without an immediately preceding caller-stream handoff", output)
                    self.assertRegex(output, r"(?m)^FAILED \(failures=1\)$", output)
                else:
                    self.assertRegex(output, r"(?m)^" + EXPECTED_RED + r" \(.*\) \.\.\. ok$", output)
                    self.assertRegex(output, r"(?m)^OK$", output)


if __name__ == "__main__":
    unittest.main()
