"""nightly-next-one builds the pre-warming .pkg from its local DMG; the tail's nightly-next-pkg job skips then.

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
    def test_bundle_size_budget_runs_in_the_foreground_after_publication_and_package_signing(self) -> None:
        one = job_block("nightly-next-one")
        hand = one.index("Hand the Mac to a newer nightly-next push after the feed")
        budget = one.index("      - name: Bundle size budget\n")
        pkg = one.index("id: one-pkg\n")
        release = one.index("      - name: Release the Nightly build source reservation\n")
        wipe = one.index("      - name: Wipe this job's credentials and temp files\n")
        self.assertLess(hand, budget)
        self.assertLess(pkg, budget)
        self.assertLess(release, budget)
        self.assertLess(budget, wipe)
        self.assertNotIn("Start the bundle size budget", one)
        script = "verify-final-dmg-bundle-size-budget.sh"
        self.assertEqual(one.count(script), 1)
        report = one[budget:wipe]
        self.assertIn(f'run: bash "$PUBLISH_TOOLING/ci/nightly-steps/{script}"\n', report)
        self.assertIn("steps.upload_next_appcasts.outputs.feed_written == 'true'", report)
        self.assertIn("BUNDLE_SIZE_PUBLISHED_FEED: nightly-out/appcast-arm64.xml", report)
        self.assertNotIn("GH_DOWNLOAD_TOKEN", report)
        # A busy train sets NEWER_PUSH_WAITING on nearly every published build; skipping on it left
        # NOW's next_app_installed_mb unread for days (bundle-size-falls, 2026-12-13).
        self.assertNotIn("NEWER_PUSH_WAITING", report)
        self.assertIn("continue-on-error: true", report)
        self.assertIn("timeout-minutes: 5", report)

    def test_one_job_builds_pkg_after_feed_before_keychain_cleanup(self) -> None:
        one = job_block("nightly-next-one")
        step = one.index("id: one-pkg\n")
        self.assertLess(one.index("Hand the Mac to a newer nightly-next push after the feed"), step)
        self.assertLess(step, one.index("      - *x72\n"))
        fence = one.index("id: one-pkg-fence")
        self.assertLess(fence, step)
        cond = one[fence:].split("\n", 2)[1]
        for part in ("feed_written == 'true'", "!env.LEFT_SLOT", "!env.NEWER_PUSH_WAITING",
                     "vars.NIGHTLY_NEXT_PKG_IN_ONE != 'off'", "vars.NIGHTLY_NEXT_PKG != 'off'"):
            self.assertIn(part, cond)
        self.assertIn('"$PUBLISH_TOOLING/ci/nightly-steps/next-pkg.sh" "$NIGHTLY_DMG_IMMUTABLE"', one[step:step + 600])
        self.assertIn("pkg: ${{ steps.one-pkg.outputs.uploaded }}", one)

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
        # cmux#83375 moved step-level notes to a job index. Check the actual
        # two-hop reference, including the package step and its link target.
        self.assertTrue(NOTE.exists())
        self.assertRegex(WORKFLOW.read_text(), r"(?m)^  # Why: jobs/nightly-next-one\.md\n  nightly-next-one:$")
        index = NOTE.parent / "jobs/nightly-next-one.md"
        step = "- step `Build, sign, notarize and upload the pre-warming .pkg`:"
        lines = [line for line in index.read_text().splitlines() if line.startswith(step)]
        self.assertTrue(lines, "package step is missing from the job notes index")
        link = f"[{NOTE.name}](../{NOTE.name})"
        self.assertTrue(any(link in line for line in lines), lines)


if __name__ == "__main__":
    unittest.main()
