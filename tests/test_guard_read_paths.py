#!/usr/bin/env python3
"""The release-notary routes take the paths their guards read from ci/release-notary-reads.txt, not a hand list.

cmux#60636 moved a script call into scripts/ci/linux-release-sign.sh and cmux#60912 capped a wait in
.github/workflows/cmux-next-hot-verify.yml; each broke a release-notary guard that read the file, and each merged with
that guard skipped (hosted#1651). scripts/ci/guard_read_paths.py --write generates the lists; this is their detector.
"""
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ci_steps  # noqa: E402
import detect_linux_guard_changes  # noqa: E402
import guard_read_paths  # noqa: E402

INCIDENTS = {
    "cmux#60636": [".github/workflows/cmux-tui-artifacts.yml", "scripts/ci/linux-release-sign.sh"],
    "cmux#60912": [".github/workflows/cmux-next-hot-verify.yml"],
}


class GuardReadPathsTests(unittest.TestCase):
    def test_the_generated_lists_match_what_the_guards_read(self) -> None:
        done = subprocess.run([sys.executable, "scripts/ci/guard_read_paths.py", "--check"], cwd=ROOT,
                              capture_output=True, text=True, timeout=600)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_the_incident_diffs_run_the_guards_they_broke(self) -> None:
        table = ci_steps.load()
        for pr, paths in INCIDENTS.items():
            with self.subTest(pr=pr):
                self.assertIn("release-notary", detect_linux_guard_changes.classify_feat(paths))
                self.assertTrue(ci_steps.routed(table.steps["nightly-guards"], paths, pr_scope=True))
                self.assertTrue(ci_steps.routed(table.steps["guard-steps-reached"], paths, pr_scope=True))

    def test_the_routes_read_the_generated_lists(self) -> None:
        table = ci_steps.load()
        self.assertEqual(table.steps["nightly-guards"].inputs_from, "ci/release-notary-reads.txt")
        self.assertEqual(table.steps["guard-steps-reached"].inputs_from, "ci/guard-reads.txt")
        self.assertEqual(detect_linux_guard_changes.RELEASE_NOTARY_READS, "ci/release-notary-reads.txt")

    def test_a_folder_walk_is_not_a_route(self) -> None:
        """A whole-tree folder like cmux-tui/** would run release-notary on 3 of 4 pull requests."""
        for name in guard_read_paths.OUTPUTS:
            listed = guard_read_paths.load(name)
            with self.subTest(name=name):
                self.assertFalse([glob for glob in listed if glob.endswith("/**") or glob in ("**", "*")])


if __name__ == "__main__":
    unittest.main()
