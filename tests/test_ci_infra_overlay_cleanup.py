#!/usr/bin/env python3
"""The cmux-infra overlay's EXIT trap never fails its step (docs/ci/nightly-workflow-notes/
2026-12-11-ci-infra-overlay-cleanup-never-fails.md): every `trap 'rm -rf "$work"' EXIT` in the overlay copies ends in a
command that cannot fail, and a trap like it run under set -e exits 0 when the remove fails."""
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
FILES = [ROOT / ".github/workflows/nightly.yml"]  # scripts/ci/ci_infra_overlay.sh: cmux-infra carries the same fix


class OverlayCleanup(unittest.TestCase):
    def test_no_bare_rm_trap(self):
        for f in FILES:
            self.assertNotIn("trap 'rm -rf \"$work\"' EXIT", f.read_text(), f"{f}: a bare rm trap fails the step")

    def test_trap_survives_a_failed_remove(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        trap = next(l.strip() for l in text.splitlines() if l.strip().startswith("trap ") and "left for the runner hook" in l and '$work' in l)
        with tempfile.TemporaryDirectory() as d:
            script = f'set -euo pipefail\nrm() {{ echo "rm: cannot remove: Directory not empty" >&2; return 1; }}\nwork={d}\n{trap}\ntrue\n'
            r = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn("::warning::", r.stdout)


if __name__ == "__main__":
    unittest.main()
