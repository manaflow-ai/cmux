#!/usr/bin/env python3
"""cloud-journey-prod.yml: a failed cmux-tui build is never a journey result, and every run deletes its own machines.

Leo, 2026-12-01: "normal cloud working is the gate to launch". In one day 15 of 33 red production journey runs were the
cmux-tui build failing before any machine was made, and 3 more the journey team full at 20 of 20 with earlier runs'
leftovers. The build now goes on past a failure and the journey runs a published build
(scripts/cmux-next/cloud-journey-prebuilt-tui.py, the commit's own or the Cloud machine channel's last green); with
none the run is "not run": the journey step skips and the red-journey issue is neither opened nor closed. An always()
step deletes the machines the run's tag names, whatever ended the run.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cloud-journey-prod.yml"


def journey_job(text: str) -> str:
    start = text.index("\n  journey:\n")
    end = text.index("\n  preclaim:\n")
    return text[start:end]


def step(job: str, marker: str) -> str:
    """The one step whose block holds MARKER (a name, uses or id line)."""
    blocks = re.split(r"\n(?=      - )", job)
    hits = [b for b in blocks if marker in b]
    if len(hits) != 1:
        raise AssertionError(f"{marker!r}: {len(hits)} steps")
    return hits[0]


class NotRunTests(unittest.TestCase):
    def setUp(self):
        self.job = journey_job(WORKFLOW.read_text())

    def test_every_step_to_the_binary_goes_on_past_a_failure(self):
        for marker in (
            "name: Install Linux cmux-tui build dependencies",
            "name: Set up cmux-tui Rust",
            "id: ghostty-zig-version",
            "uses: mlugg/setup-zig@",
            "name: Restore the Zig global cache",
            "id: rust-cache\n",
            "name: Save the built cmux-tui target",
            "id: build-cmux-tui",
        ):
            self.assertIn("continue-on-error: true", step(self.job, marker), marker)

    def test_scheduled_probe_checks_for_a_published_binary_before_any_build_work(self):
        published = step(self.job, "id: published-tui\n")
        self.assertIn(
            "if: env.SELECTED == 'true' && (github.event_name == 'schedule' || inputs.v2_wakes)", published
        )
        self.assertIn("continue-on-error: true", published)
        self.assertIn("timeout-minutes:", published)
        self.assertIn('cloud-journey-prebuilt-tui.py --commit "$COMMIT"', published)
        self.assertIn("COMMIT: ${{ steps.journey-checkout.outputs.commit }}", published)
        for marker in (
            "name: Install Linux cmux-tui build dependencies",
            "name: Set up cmux-tui Rust",
            "id: ghostty-zig-version",
            "uses: mlugg/setup-zig@",
            "id: zig-cache\n",
            "id: rust-cache\n",
            "name: Free cmux-tui target disk before build",
            "id: build-cmux-tui\n",
        ):
            build_step = step(self.job, marker)
            self.assertLess(self.job.index(published), self.job.index(build_step))
            self.assertIn("if: env.SELECTED == 'true' && steps.published-tui.outputs.path == ''", build_step)
        tui = step(self.job, "id: tui\n")
        self.assertIn("PUBLISHED: ${{ steps.published-tui.outputs.path }}", tui)
        self.assertLess(tui.index('if [ -n "$PUBLISHED" ]'), tui.index('if [ -n "$BUILT" ]'))
        self.assertIn('cat "$RUNNER_TEMP/published-tui.out" >> "$GITHUB_OUTPUT"', tui)

    def test_a_slow_build_is_bounded_so_the_journey_still_runs(self):
        # 2026-12-09: cold cmux-tui builds ran 34 to 58+ min of the job's 75, and the job timed out before the journey.
        build = step(self.job, "id: build-cmux-tui\n")
        m = re.search(r"timeout-minutes: (\d+)", build)
        self.assertIsNotNone(m, "the cmux-tui build has no timeout-minutes")
        self.assertLessEqual(int(m.group(1)), 25)
        self.assertIn("continue-on-error: true", build)

    def test_a_failed_build_takes_a_published_build(self):
        tui = step(self.job, "id: tui\n")
        self.assertIn("steps.build-cmux-tui.outcome == 'success'", tui)
        self.assertIn("cloud-journey-prebuilt-tui.py", tui)
        self.assertIn("steps.journey-checkout.outputs.commit", tui)
        journey = step(self.job, "id: journey\n")
        self.assertIn("CMUX_TUI: ${{ steps.tui.outputs.path }}", journey)
        self.assertNotIn("steps.build-cmux-tui.outputs.path", journey)

    def test_each_build_frees_target_disk_and_disables_incremental_state(self):
        builds = [b for b in re.split(r"\n      - ", self.job) if "cargo build -p cmux-tui" in b]
        self.assertEqual(len(builds), 1, "the production matrix has one cmux-tui build")
        build = builds[0]
        self.assertIn('CARGO_INCREMENTAL: "0"', build)
        self.assertIn("name: Free cmux-tui target disk before build", self.job)
        self.assertIn("CARGO_TARGET_DIR: ${{ github.workspace }}/cmux-tui/target", self.job)

        preclaim = WORKFLOW.read_text().split("\n  preclaim:\n", 1)[1]
        preclaim_build = next(b for b in re.split(r"\n      - ", preclaim) if "cargo build -p cmux-tui" in b)
        self.assertIn('CARGO_INCREMENTAL: "0"', preclaim_build)
        self.assertIn("name: Free cmux-tui target disk before build", preclaim)
        self.assertIn("CARGO_TARGET_DIR: ${{ github.workspace }}/cmux-tui/target", preclaim)

    def test_a_failed_build_frees_its_output_before_the_fallback(self):
        # Runs 48087048573, 48091245515, 48096232040: the debug build stopped on a full work disk, and the published
        # build's download, setup-bun and the red-journey report then failed ENOSPC too.
        tui = step(self.job, "id: tui\n")
        free = tui.index("rm -rf cmux-tui/target")
        self.assertLess(tui.index('if [ -n "$BUILT" ]'), free, "a good build keeps its binary")
        self.assertLess(free, tui.index("cloud-journey-prebuilt-tui.py"), "the space is freed before the download")

    def test_journey_build_frees_target_disk_and_disables_incremental(self):
        free = step(self.job, "name: Free cmux-tui target disk before build")
        build = step(self.job, "id: build-cmux-tui\n")
        self.assertIn("CARGO_TARGET_DIR: ${{ github.workspace }}/cmux-tui/target", free)
        self.assertIn('CARGO_INCREMENTAL: "0"', build)
        self.assertLess(self.job.index(free), self.job.index(build))

    def test_preclaim_build_frees_target_disk_and_disables_incremental(self):
        preclaim = "\n  preclaim:\n" + WORKFLOW.read_text().split("\n  preclaim:\n", 1)[1]
        free = step(preclaim, "name: Free cmux-tui target disk before build")
        build = step(preclaim, "id: build-cmux-tui\n")
        self.assertIn("CARGO_TARGET_DIR: ${{ github.workspace }}/cmux-tui/target", free)
        self.assertIn('CARGO_INCREMENTAL: "0"', build)
        self.assertLess(preclaim.index(free), preclaim.index(build))

    def test_no_binary_is_not_run(self):
        self.assertIn("if: env.SELECTED == 'true' && steps.tui.outputs.path != ''", step(self.job, "id: journey\n"))
        self.assertIn("steps.tui.outputs.path == ''", step(self.job, "name: Journey not run"))
        self.assertIn("steps.journey.outcome != 'skipped'", step(self.job, "name: Open, update or close the red-journey issue"))

    def test_the_issue_step_is_bounded_and_never_the_verdict(self):
        # Run 46626935983: 35 of 56 min in this step's rate-limited lookups, which kept runs overlapping.
        issue = step(self.job, "name: Open, update or close the red-journey issue")
        m = re.search(r"timeout-minutes: (\d+)", issue)
        self.assertIsNotNone(m, "the issue step has no timeout-minutes")
        self.assertLessEqual(int(m.group(1)), 10)
        self.assertIn("continue-on-error: true", issue)

    def test_every_run_deletes_its_own_machines(self):
        cleanup = step(self.job, "name: Delete this run's machines")
        self.assertIn("if: always()", cleanup)
        self.assertIn("timeout-minutes:", cleanup)
        self.assertIn("--cleanup-tag", cleanup)
        self.assertIn("--sign-in oidc", cleanup)
        # And the sweep may ask GitHub whether a run that named a machine has finished.
        self.assertIn("GH_TOKEN: ${{ github.token }}", step(self.job, "id: journey\n"))


if __name__ == "__main__":
    unittest.main()
