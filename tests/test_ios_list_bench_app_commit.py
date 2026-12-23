#!/usr/bin/env python3
"""The iPhone list bench refuses an app that is not the commit it was asked to measure.

A round of the Workspaces list bench (msb-ios-metal, 2026-12-22) ran `ios-live up` with a short SHA. The slot's host
fetches only a full SHA from GitHub, so the up failed, and every run that followed benched the slot's older app with no
error: none of its records had the readings the newer app writes. cmux-next-ios/scripts/list-bench-ios.sh now takes
`--sha`, resolves it to the full SHA, and before the launch requires the slot's state to name that commit as its base
with no patch and no live patches, and the installed app's Info.plist CmuxMobileSourceCommit to equal it. host.json
records both; an app that wrote no LISTBENCH-HOST line is refused too.
"""
from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/list-bench-ios.sh"


class ListBenchAppCommitTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = SCRIPT.read_text()

    def run_script(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["bash", str(SCRIPT), *args], capture_output=True, text=True, timeout=30, cwd=ROOT)

    def test_no_sha_is_refused_before_any_host_is_touched(self) -> None:
        run = self.run_script("--fixture", "n50")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("--sha SHA", run.stderr)

    def test_a_sha_that_names_no_commit_is_refused(self) -> None:
        run = self.run_script("--sha", "0000000000000000000000000000000000000bad")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("names no commit", run.stderr)

    def test_the_sha_is_resolved_to_its_full_form(self) -> None:
        self.assertIn('want_sha="$(GIT_NO_LAZY_FETCH=1 git -C "$top" rev-parse -q --verify "$sha^{commit}"', self.source)
        self.assertIn('[[ "$want_sha" =~ ^[0-9a-f]{40}$ ]]', self.source)

    def test_the_slot_and_the_app_are_checked_before_the_launch(self) -> None:
        state_at = self.source.index('[[ "${state_base:-}" == "$want_sha" && "${state_patch:-}" == none && "${state_live:-}" == 0 ]]')
        app_at = self.source.index('[[ "$app_commit" == "$want_sha" ]]')
        launch_at = self.source.index('hostsh "relaunch ')
        self.assertLess(state_at, launch_at)
        self.assertLess(app_at, launch_at)
        self.assertIn("plutil -extract CmuxMobileSourceCommit raw", self.source)

    def test_host_json_names_the_commit_asked_for_and_the_apps(self) -> None:
        line = next(l for l in self.source.splitlines() if "host.json" in l and l.startswith("printf"))
        self.assertIn('"sha": "%s"', line)
        self.assertIn('"appCommit": "%s"', line)
        self.assertIn('"$want_sha" "$app_commit"', line)

    def test_an_app_that_said_nothing_of_its_settings_is_refused(self) -> None:
        self.assertIn('[[ -n "$app_host" ]] || die', self.source)
        self.assertNotIn('if [[ -n "$app_host" ]]; then', self.source)


if __name__ == "__main__":
    unittest.main()
