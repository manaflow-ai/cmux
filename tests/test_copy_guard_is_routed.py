#!/usr/bin/env python3
"""A pull request that edits a file under scripts/ci/ in cmux runs the copy guard.

cmux#78403, #76851, #78425 and #78628 edited cmux-side copies of this tree. The guard that refuses it
(cmux tests/test_scripts_ci_moved_to_cmux_infra.py) is a linux-guard test; a PR into feat-cmux-next skips the guard
group and runs only the tests focused_tests.plan selects, and the plan selects a test only when it names the changed
path. The guard names .github/ci-infra.manifest, not scripts/ci/workflow_twins_known_drift.tsv, so those PRs ran
no copy guard and merged: the base red test_listed_files_match_their_digest. focused-tests-extra.json now routes it.
Detector: this test.
"""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "scripts" / "ci"))
import focused_tests  # noqa: E402

GUARD = "tests/test_scripts_ci_moved_to_cmux_infra.py"
# The files those four pull requests changed under scripts/ci, and the manifest the pin bump writes.
EDITED = ("scripts/ci/ensure-swift.sh", "scripts/ci/package-test-lane.sh", "scripts/ci/signing_runner.py",
          "scripts/ci/workflow_twins_known_drift.tsv", ".github/ci-infra.manifest")


class CopyGuardIsRouted(unittest.TestCase):
    def test_no_rule_routes_the_deleted_guard(self) -> None:
        # RFD 0284 step 3 deletes the test in cmux; a rule naming it would fail the focused run there. The copy
        # guard itself runs from fast_gate_static_checks (COPY_GUARD), which skips when the file is absent.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts" / "ci").mkdir(parents=True)
            (root / "scripts/ci/focused-tests-extra.json").write_text(
                (HERE.parent / "scripts/ci/focused-tests-extra.json").read_text())
            for path in EDITED:
                picked = {item["path"] for item in focused_tests.plan(root, [path])["python"]}
                self.assertNotIn(GUARD, picked, f"{path} routes the copy test, absent after the cmux deletion")


if __name__ == "__main__":
    unittest.main()
