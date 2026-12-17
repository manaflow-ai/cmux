#!/usr/bin/env python3
"""RC preparation bundles an exact cmux-tui tree or fails naming it: no publisher wait, no fallback tree.

manaflow-ai/cmux#85923 moves the RC-preparation rules of nightly.yml's "Bundle the cmux-tui client" step into
the bundle script (nightly.yml sets CMUX_TUI_RC_PREPARE to the pinned RC commit), and the "Diff the states
against the previous nightly" step's run block into visual-gate-diff-previous.sh, to keep nightly.yml under
its size budget.

Run: python3 tests/test_ci_nightly_rc_prepare_bundle.py (a second; runs only the script's RC block).
"""

from __future__ import annotations

import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEP = ROOT / "scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"
DIFF = ROOT / "scripts/ci/nightly-steps/visual-gate-diff-previous.sh"
KEY = "b" * 40
PIN = "c" * 40
KNOBS = (("SELF_REQUEST_WAIT_SECONDS", None), ("BUNDLE_WAIT_BUDGET_SECONDS", None),
         ("LIVE_PRODUCER_BUDGET_SECONDS", None), ("BUNDLE_FALLBACK_SEARCH_SECONDS", "120"), ("CLIENT_FALLBACK", "on"))


def rc_block() -> str:
    lines = STEP.read_text().splitlines()
    start = next((i for i, line in enumerate(lines) if line.startswith('if [[ -n "${CMUX_TUI_RC_PREPARE:-}" ]]')), None)
    if start is None:
        raise AssertionError(f"{STEP.name} has no CMUX_TUI_RC_PREPARE block")
    return "\n".join(lines[start:lines.index("fi", start) + 1])


def run(block: str, tail: str, pin: str) -> subprocess.CompletedProcess:
    env = {"PATH": os.environ["PATH"], "CMUX_TUI_CLIENT_KEY": KEY, "CMUX_TUI_TREE_CLIENT_FALLBACK": "on",
           "CMUX_TUI_TREE_BUNDLE_FALLBACK_SEARCH_SECONDS": "120", "CMUX_TUI_RC_PREPARE": pin}
    return subprocess.run(["bash", "-e", "-c", block + "\n" + tail], env=env, text=True, capture_output=True, timeout=5)


class RcPrepareBundleTests(unittest.TestCase):
    def test_rc_preparation_turns_off_every_wait_and_fallback(self):
        block = rc_block()
        for pin in (PIN, ""):
            shown = run(block, "env", pin)
            self.assertEqual(shown.returncode, 0, shown.stderr)
            for key, default in KNOBS:
                expected = ("off" if key == "CLIENT_FALLBACK" else "0") if pin else default
                value = next((line.split("=", 1)[1] for line in shown.stdout.splitlines()
                              if line.startswith(f"CMUX_TUI_TREE_{key}=")), None)
                self.assertEqual(value, expected, (pin, key))

    def test_a_failure_names_the_tree_and_the_pin_only_in_rc_preparation(self):
        block = rc_block()
        for pin, named in ((PIN, True), ("", False)):
            failed = run(block, "false", pin)
            self.assertNotEqual(failed.returncode, 0)
            self.assertEqual(KEY in failed.stderr and PIN in failed.stderr, named, failed.stderr)
        ok = run(block, "true", PIN)
        self.assertEqual((ok.returncode, ok.stderr), (0, ""))

    def test_the_visual_diff_runs_in_its_own_bounded_process_group(self):
        self.assertTrue(DIFF.is_file() and os.access(DIFF, os.X_OK), DIFF)
        text = DIFF.read_text()
        self.assertIn("setpgrp", text)
        self.assertIn("kill KILL=>-$p", text)
        self.assertIn("480 python3 -I scripts/ci/desktop_visual_diff.py", text)
        subprocess.run(["bash", "-n", str(DIFF)], check=True, timeout=5)


if __name__ == "__main__":
    unittest.main()
