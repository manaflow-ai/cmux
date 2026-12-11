#!/usr/bin/env python3
"""The machine channel's journey baseline is not thrown away by the next feat-cmux-next push.

With cancel-in-progress each push cancelled the last push's baseline about 1 min in (~1.1k runner-min/day, NOW
ci_minutes top_cancelled_after_start, 2026-11-29), so few runs kept one. A started baseline now finishes, and a push
whose channel build already has a green baseline from this UTC hour reuses it from the cache.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github" / "workflows" / "cloud-machine-channel-journey.yml"


class BaselineTest(unittest.TestCase):
    def setUp(self) -> None:
        self.job = yaml.safe_load(WF.read_text())["jobs"]["machine-channel-journey-baseline"]
        self.steps = {s.get("id") or s.get("name") or s.get("uses"): s for s in self.job["steps"]}

    def test_a_started_baseline_is_not_cancelled_by_the_next_push(self) -> None:
        # No group at all: a pending job in a group per ref is cancelled by the next push and takes its caller's
        # run with it (tests/test_cmux_machine_channel_no_run_cancel.py).
        self.assertNotIn("concurrency", self.job)

    def test_keyed_on_the_channel_build_and_hour(self) -> None:
        run = self.steps["channel"]["run"]
        self.assertIn("cloud-machine.json", run)
        self.assertIn("machine-channel-journey-baseline-$commit-$(date -u +%Y%m%d%H)", run)
        self.assertTrue(str(self.steps["reuse"]["uses"]).startswith("actions/cache/restore@"))
        self.assertEqual(self.steps["reuse"]["with"]["key"], "${{ steps.channel.outputs.key }}")

    def test_a_hit_skips_the_journey_and_still_uploads(self) -> None:
        journey = next(s for s in self.job["steps"] if s.get("run") == "bash scripts/cmux-next/cloud-journey-ci.sh")
        self.assertEqual(journey["if"], "steps.reuse.outputs.cache-hit != 'true'")
        up = next(s for s in self.job["steps"] if "upload-artifact" in str(s.get("uses", "")))
        self.assertNotIn("if", up)

    def test_only_a_green_baseline_is_saved(self) -> None:
        save = next(s for s in self.job["steps"] if str(s.get("uses", "")).startswith("actions/cache/save@"))
        # Only a feat-cmux-next push's baseline is read again by that hour's later pushes, so only it is saved.
        self.assertEqual(save["if"], "steps.green.outputs.keep == 'true' && github.ref == 'refs/heads/feat-cmux-next'")
        self.assertIn('!= "fail"', self.steps["green"]["run"])
        self.assertEqual(save["with"]["path"], self.steps["reuse"]["with"]["path"])


if __name__ == "__main__":
    unittest.main()
