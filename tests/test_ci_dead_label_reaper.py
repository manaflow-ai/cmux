#!/usr/bin/env python3
"""scripts/ci/dead_label_reaper.py cancels only runs queued past the bound on a dead label, or with no jobs."""
from __future__ import annotations

import datetime as dt
import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("dead_label_reaper", ROOT / "scripts" / "ci" / "dead_label_reaper.py")
reaper = importlib.util.module_from_spec(spec)
sys.modules["dead_label_reaper"] = reaper
spec.loader.exec_module(reaper)

NOW = dt.datetime(2026, 11, 29, 18, 0, tzinfo=dt.timezone.utc)
DAY = 24 * 3600
LIVE = reaper.live_set()


def run(rid, created, status="queued"):
    return {"id": rid, "status": status, "created_at": created, "path": "w.yml", "head_branch": "b"}


def job(labels, status="queued"):
    return {"status": status, "labels": labels}


class Classify(unittest.TestCase):
    def c(self, r, jobs):
        return reaper.classify(r, jobs, LIVE, now=NOW, min_age_seconds=DAY)

    def test_live_set_is_the_lint_file(self):
        self.assertEqual(reaper.LIVE_FILE, ROOT / ".github" / "live-runner-labels.txt")
        self.assertIn("cmux-linux", LIVE)

    def test_dead_labels(self):
        old = run(1, "2026-11-25T16:15:00Z")
        self.assertEqual(self.c(old, [job(["blacksmith-2vcpu-ubuntu-2404", "cmux-row10-probe"])]),
                         "dead label blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe")
        self.assertEqual(self.c(old, [job(["cmux-gha-retired"])]), "dead label cmux-gha-retired")

    def test_no_jobs_past_bound(self):
        self.assertEqual(self.c(run(1, "2026-09-13T09:19:11Z"), []), "no jobs")

    def test_preserved(self):
        old = run(1, "2026-11-25T16:15:00Z")
        self.assertIsNone(self.c(old, [job(["cmux-linux"])]))  # live label: a capacity question, not ours
        self.assertIsNone(self.c(old, [job(["self-hosted", "linux", "x64", "cmux-fleet-linux-x64"])]))
        self.assertIsNone(self.c(old, [job(["blacksmith-4vcpu-ubuntu-2404"], status="completed")]))
        self.assertIsNone(self.c(run(1, "2026-11-29T00:00:00Z"), [job(["blacksmith-4vcpu-ubuntu-2404"])]))  # < 24 h
        self.assertIsNone(self.c(run(1, "2026-11-25T16:15:00Z", status="in_progress"), []))


class Reap(unittest.TestCase):
    def api(self, calls, runs, jobs, fail_cancel=()):
        def call(path, method="GET"):
            calls.append((method, path))
            if "/actions/runs?" in path:
                return {"workflow_runs": runs}
            if path.endswith("/jobs?per_page=100"):
                return {"jobs": jobs[int(path.split("/")[-2])]}
            rid = int(path.split("/")[-2])
            if path.endswith("/cancel") and rid in fail_cancel:
                raise RuntimeError("409")
            return {}
        return call

    def test_cleanup_cancels_and_force_cancels(self):
        calls, lines = [], []
        runs = [run(1, "2026-09-13T09:19:11Z"), run(2, "2026-11-25T16:15:00Z"), run(3, "2026-11-25T16:15:00Z")]
        jobs = {1: [], 2: [job(["blacksmith-2vcpu-ubuntu-2404"])], 3: [job(["cmux-linux"])]}
        acted, failures = reaper.reap(self.api(calls, runs, jobs, fail_cancel={1}), "o/r", LIVE, cleanup=True,
                                      min_age_seconds=DAY, max_actions=10, now=NOW, out=lines.append)
        self.assertEqual((acted, failures), (2, 0))
        posts = [p for m, p in calls if m == "POST"]
        self.assertEqual(posts, ["repos/o/r/actions/runs/1/cancel", "repos/o/r/actions/runs/1/force-cancel",
                                 "repos/o/r/actions/runs/2/cancel"])

    def test_dry_run_posts_nothing_and_respects_limit(self):
        calls = []
        runs = [run(i, "2026-09-13T09:19:11Z") for i in range(5)]
        acted, _ = reaper.reap(self.api(calls, runs, {i: [] for i in range(5)}), "o/r", LIVE, cleanup=False,
                               min_age_seconds=DAY, max_actions=3, now=NOW, out=lambda _: None)
        self.assertEqual(acted, 3)
        self.assertFalse([c for c in calls if c[0] == "POST"])


class Workflow(unittest.TestCase):
    def test_workflow_runs_the_script_on_a_live_label(self):
        text = (ROOT / ".github" / "workflows" / "ci-dead-label-reaper.yml").read_text()
        self.assertIn("python3 scripts/ci/dead_label_reaper.py", text)
        self.assertIn("'cmux-gcp-queue-jit-x64'", text)
        self.assertIn("cmux-gcp-queue-jit-x64", LIVE)


if __name__ == "__main__":
    unittest.main()
