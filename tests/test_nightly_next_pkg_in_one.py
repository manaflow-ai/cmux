"""The tail's nightly-next-pkg job builds the pre-warming .pkg; nightly-next-one built it until RFD 0217.

Why: docs/ci/nightly-workflow-notes/2026-11-30-nightly-next-pkg-in-one.md
"""
from __future__ import annotations

import importlib.util
import sys
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
NOTE = ROOT / "docs/ci/nightly-workflow-notes/2026-11-30-nightly-next-pkg-in-one.md"
SCRIPT = ROOT / "scripts/ci/nightly-steps/next-pkg.sh"
ONE_PUBLISH_NOTE = ROOT / "docs/ci/nightly-workflow-notes/2026-12-13-nightly-next-one-publish.md"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text()
    match = re.search(rf"^  {re.escape(name)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", text, re.S | re.M)
    assert match, name
    return match.group(1)


def load_record_module():
    # By name: a path load made a second module object for the file other tests import (test_script_module_loads).
    ci = str(ROOT / "scripts" / "ci")
    if ci not in sys.path:
        sys.path.insert(0, ci)
    return importlib.reload(importlib.import_module("nightly_published_build"))


class PkgInOne(unittest.TestCase):
    def test_bundle_size_budget_runs_in_the_foreground_on_the_signer_before_its_cleanup(self) -> None:
        # RFD 0217 (Leo: "signer only signs, compile anywhere"): the signer hands the selected build to
        # nightly-next-one-publish and measures the final DMG on its own Mac before its cleanup; the
        # publication job runs on the need-secret pool, which has no hdiutil.
        one = job_block("nightly-next-one")
        hand = one.index("      - name: Hand the selected build to the publication job\n")
        budget = one.index("      - name: Bundle size budget\n")
        release = one.index("      - name: Release the Nightly build source reservation\n")
        wipe = one.index("      - name: Wipe this job's credentials and temp files\n")
        self.assertLess(hand, budget)
        self.assertLess(budget, release)
        self.assertLess(budget, wipe)
        self.assertNotIn("Start the bundle size budget", one)
        script = "verify-final-dmg-bundle-size-budget.sh"
        self.assertEqual(one.count(script), 1)
        report = one[budget:release]
        self.assertIn(f'run: bash "$PUBLISH_TOOLING/ci/nightly-steps/{script}"\n', report)
        self.assertIn("steps.source.outcome == 'success'", report)
        # A busy train sets NEWER_PUSH_WAITING on nearly every published build; skipping on it left
        # NOW's next_app_installed_mb unread for days (bundle-size-falls, 2026-12-13).
        self.assertNotIn("NEWER_PUSH_WAITING", report)
        self.assertIn("continue-on-error: true", report)
        self.assertIn("timeout-minutes: 5", report)
        self.assertNotIn(script, job_block("nightly-next-one-publish"))

    def test_the_signer_builds_no_pkg_so_the_tail_job_does(self) -> None:
        # RFD 0217: the .pkg is built after the feed, which the signer no longer writes; nightly-next-pkg in
        # the tail builds it (it skips only when a published record says one_pkg).
        one = job_block("nightly-next-one")
        self.assertNotIn("id: one-pkg", one)
        self.assertNotIn("next-pkg.sh", one)
        self.assertNotIn("next-pkg.sh", job_block("nightly-next-one-publish"))
        self.assertIn("needs.published-build.outputs.one_pkg != 'true'", job_block("nightly-next-pkg"))

    def test_tail_job_skips_when_one_job_uploaded(self) -> None:
        self.assertIn("needs.published-build.outputs.one_pkg != 'true'", job_block("nightly-next-pkg"))
        self.assertIn("one_pkg: ${{ steps.record.outputs.one_pkg }}", job_block("published-build"))

    def test_record_carries_one_pkg_and_old_records_stay_valid(self) -> None:
        m = load_record_module()
        needs = {"nightly-next-one": {"result": "success", "outputs": {"pkg": "true"}}}
        rec = m.record(needs, "1", "1", "a" * 40)
        self.assertEqual(rec["one_pkg"], "true")
        self.assertTrue(m.valid(rec))
        old = {k: v for k, v in rec.items() if k != "one_pkg"}
        self.assertTrue(m.valid(old))
        self.assertEqual(m.record({}, "1", "1", "a" * 40)["one_pkg"], "")

    def test_script_reports_upload_only_when_both_keys_land(self) -> None:
        text = SCRIPT.read_text()
        self.assertIn('echo "uploaded=true" >>"$GITHUB_OUTPUT"', text)

    def test_note_linked(self) -> None:
        # The job keeps one `# Why: jobs/<job>.md` line; its step and key notes are linked from that file (#83375).
        self.assertTrue(NOTE.exists())
        self.assertTrue(ONE_PUBLISH_NOTE.exists())
        self.assertIn(ONE_PUBLISH_NOTE.name, NOTE.read_text())


if __name__ == "__main__":
    unittest.main()
