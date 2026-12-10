#!/usr/bin/env python3
"""scripts/cmux-next/check-objc-selectors.sh, the fleet step wrapper of check-objc-selectors.py.

The controller allowlists the wrapper with three argument lists only (none, --probe,
--probe --write); the wrapper refuses any other, so a step cannot point the check at another
tree (--root, --source). With no arguments it runs the table check on this checkout.
"""
from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "scripts/cmux-next/check-objc-selectors.sh"
CHECK = ROOT / "scripts/cmux-next/check-objc-selectors.py"


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["/bin/bash", str(WRAPPER), *args], capture_output=True, text=True, cwd="/")


class CheckObjcSelectorsStepTests(unittest.TestCase):
    def test_refuses_arguments_outside_the_allowlist(self) -> None:
        for args in (["--root", "/tmp"], ["--source", "x"], ["--write"], ["--probe", "--write", "--list"],
                     ["--write", "--probe"], ["--probe --write"], ["--probe", ""]):
            with self.subTest(args=args):
                done = run(*args)
                self.assertEqual(done.returncode, 2, done.stderr)
                self.assertIn("arguments must be none, --probe, or --probe --write", done.stderr)

    def test_no_arguments_checks_this_checkout_from_any_directory(self) -> None:
        # From `/`, the wrapper still checks this checkout: the same summary and exit code as the check run
        # here directly, with super calls found (an empty or wrong --root reports 0 and exits 0).
        done = run()
        direct = subprocess.run([sys.executable, "-I", str(CHECK)], capture_output=True, text=True, cwd=ROOT)
        summary = re.search(r"check-objc-selectors: (\d+) super calls", done.stdout)
        self.assertIsNotNone(summary, done.stdout + done.stderr)
        self.assertGreater(int(summary.group(1)), 0, done.stdout)
        self.assertEqual(done.stdout, direct.stdout)
        self.assertEqual(done.returncode, direct.returncode, done.stderr)


class MergeAnswersTests(unittest.TestCase):
    """--merge-answers (the base autofix's heal, base-autofix-repair.sh OBJC_PROBE_ANSWERS): records a Mac's answers
    for the keys a super call needs and the table lacks; leaves every row the table has, and keys no call needs."""

    def tree(self, table: dict) -> Path:
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        src = root / "Packages/macOS/CmuxNext/Sources/Mod"
        src.mkdir(parents=True)
        (src / "W.swift").write_text(
            "import AppKit\nfinal class W: NSWindow {\n"
            "    override func removeChildWindow(_ w: NSWindow) { super.removeChildWindow(w) }\n"
            "    override func resignKey() { super.resignKey() }\n}\n")
        (root / "scripts/cmux-next").mkdir(parents=True)
        (root / "scripts/cmux-next/objc-selector-table.json").write_text(json.dumps(table, indent=1) + "\n")
        return root

    def check(self, root: Path, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(CHECK), "--root", str(root), *args],
                              capture_output=True, text=True)

    def test_records_only_the_missing_needed_keys(self) -> None:
        root = self.tree({"macos": ["26.6"], "keys": {"NSWindow call:resignKey/0": {"26.6": True}}})
        self.assertEqual(self.check(root).returncode, 1)  # probe needed: removeChildWindow has no row
        answers = root / "answers.json"
        answers.write_text(json.dumps({"macos": "27.0.1", "keys": {
            "NSWindow call:removeChildWindow/1": True,
            "NSWindow call:resignKey/0": False,  # the table has a row: kept as it is
            "NSView call:gone/0": True,  # no super call needs it: not recorded
        }}))
        done = self.check(root, "--merge-answers", str(answers))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("fixed: scripts/cmux-next/objc-selector-table.json", done.stdout)
        written = json.loads((root / "scripts/cmux-next/objc-selector-table.json").read_text())
        self.assertEqual(written["keys"], {"NSWindow call:removeChildWindow/1": {"27.0.1": True},
                                           "NSWindow call:resignKey/0": {"26.6": True}})
        self.assertEqual(written["macos"], ["26.6", "27.0.1"])
        after = self.check(root)
        self.assertEqual(after.returncode, 0, after.stderr)
        again = self.check(root, "--merge-answers", str(answers))
        self.assertNotIn("fixed:", again.stdout)  # nothing left to record: no write


if __name__ == "__main__":
    unittest.main()
