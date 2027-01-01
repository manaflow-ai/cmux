#!/usr/bin/env python3
"""Policy tests for scripts/ci/shed_superseded_runs.py over fixture runs (no network): the base autofix carrier kept by main's sweep."""

from __future__ import annotations

import datetime as dt
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/shed_superseded_runs.py"
if str(SCRIPT.parent) not in sys.path:
    sys.path.insert(0, str(SCRIPT.parent))
import shed_superseded_runs as shed  # noqa: E402

class BaseAutofixCarrierTests(unittest.TestCase):
    """2026-11-24: cmux-next base autofix completed no run for 15 hours. Its run on a pushed commit waits up to 45
    minutes for that push's exports, then queues "action exports (Mac)"; by then base has moved, the run has nothing
    running, and each sweep cancelled it as superseded-base (run 45371841534, sweep 45378739122) although it carries
    the exports of every run that deferred to it."""

    PATH = ".github/workflows/cmux-next-base-autofix.yml"

    def carrier(self, **over):
        r = {
            "id": 45371841534, "status": "in_progress", "run_attempt": 1, "event": "push",
            "head_branch": "feat-cmux-next", "head_sha": "7e9b5a72dd", "name": "cmux-next base autofix",
            "path": self.PATH, "created_at": "2026-11-24T10:08:10Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }
        r.update(over)
        return r

    def why(self, r, jobs=None):
        return shed.verdict(r, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip", "feature": "tip"}, jobs)

    def test_carrier_whose_mac_exports_wait_for_a_runner_is_kept_after_base_moves(self):
        r = self.carrier()
        done = {"status": "completed", "runner_id": 7, "steps": [{"name": "x"}]}
        waiting = {"status": "queued", "name": "action exports (Mac)", "runner_id": 0, "steps": []}
        pending = {"status": "queued", "name": "autofix feat-cmux-next", "runner_id": 0, "steps": []}
        jobs = {r["id"]: [dict(done, name="action areas the push touched"),
                          dict(done, name="exports from the push's generated files"), waiting, pending]}
        # The ordering that starved it: nothing of the run is running, and its commit is no longer the tip.
        self.assertTrue(shed.unstarted(jobs[r["id"]]))
        self.assertEqual(self.why(r, jobs), "keep:answers-every-push-since")
        self.assertEqual(self.why(self.carrier(status="queued")), "keep:answers-every-push-since")
        picks, counts = shed.plan([r, self.carrier(id=2, status="queued")], "manaflow-ai/cmux",
                                  {"feat-cmux-next": "newer-tip"}, 100, jobs)
        self.assertEqual((picks, counts), ([], {"keep:answers-every-push-since": 2}))

    def test_only_the_base_push_run_of_that_workflow_is_kept(self):
        # Another base push workflow in the same state is still shed, and so is this workflow on a lane branch.
        other = self.carrier(path=".github/workflows/ci.yml", name="CI", status="queued")
        later = dict(other, id=other["id"] + 1, created_at="2026-11-24T10:20:00Z")
        self.assertEqual(shed.verdict(other, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"},
                                      newest=shed.newest_base_runs([other, later])), "superseded-base")
        self.assertEqual(self.why(self.carrier(head_branch="feature", status="queued")), "superseded")

    def test_backend_push_runs_are_kept_even_when_no_job_has_a_runner(self):
        """2026-12-06 00:33Z to 02:26Z: cmux-linux wait was about 9 min, pushes landed every few minutes, and each
        backend.yml push run on feat-cmux-next (47598225414 among them) was shed with every job still queued.
        backend.yml's push concurrency group already keeps one running and the newest pending."""
        queued = {"status": "queued", "runner_id": 0, "steps": []}
        for status in ("queued", "in_progress"):
            r = self.carrier(id=47598225414, path=".github/workflows/backend.yml", name="backend", status=status)
            jobs = {r["id"]: [dict(queued, name="workerd-changes"), dict(queued, name="api-workerd-scope")]}
            self.assertEqual(self.why(r, jobs), "keep:coalesces-its-own-pushes", status)
        lane = self.carrier(path=".github/workflows/backend.yml", name="backend", head_branch="feature", status="queued")
        self.assertEqual(self.why(lane), "superseded")


class NewestOfWorkflowTests(unittest.TestCase):
    """2026-12-05: the scheduled sweep (it runs from main) shed every feat-cmux-next push run of the path-filtered
    cmux-next tab switch workflow as superseded-base once a later merge moved the tip, though no newer run of that
    workflow existed (run 47496884625 by sweep 47498355018): 17 runs in a row cancelled, the workflow never measured.
    A base push run is shed only behind a newer listed run of its own workflow."""

    PATH = ".github/workflows/cmux-next-tab-switch.yml"

    def tab_run(self, **over):
        r = {
            "id": 47496884625, "status": "queued", "run_attempt": 1, "event": "push",
            "head_branch": "feat-cmux-next", "head_sha": "ba3166b796", "name": "cmux-next tab switch (advisory)",
            "path": self.PATH, "created_at": "2026-12-05T08:00:43Z",
            "head_repository": {"full_name": "manaflow-ai/cmux"},
        }
        r.update(over)
        return r

    def test_newest_run_of_a_workflow_is_kept_when_the_tip_moved(self):
        r = self.tab_run()
        other = self.tab_run(id=r["id"] + 9, path=".github/workflows/cmux-next.yml", created_at="2026-12-05T08:15:00Z")
        self.assertEqual(shed.verdict(r, "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"},
                                      newest=shed.newest_base_runs([r, other])), "keep:newest-of-workflow")
        picks, _ = shed.plan([r, other], "manaflow-ai/cmux", {"feat-cmux-next": "newer-tip"}, 10)
        self.assertNotIn(r["id"], [p["id"] for p, _ in picks])

    def test_older_run_behind_a_newer_run_of_its_workflow_is_shed(self):
        r = self.tab_run()
        later = self.tab_run(id=r["id"] + 1, head_sha="c0ffee", created_at="2026-12-05T08:15:00Z")
        picks, _ = shed.plan([r, later], "manaflow-ai/cmux", {"feat-cmux-next": "c0ffee"}, 10)
        self.assertEqual([(p["id"], why) for p, why in picks], [(r["id"], "superseded-base")])


REPO = "manaflow-ai/cmux"
TIPS = {"feat-cmux-next": "tip"}


def base_run(**over):
    r = {"id": 47484648780, "status": "queued", "run_attempt": 1, "event": "push", "head_branch": "feat-cmux-next",
         "head_sha": "c15fd75f9c", "name": "cmux-tui headless debug daemon",
         "path": ".github/workflows/cmux-tui-headless-debug.yml", "created_at": "2026-12-05T05:35:57Z",
         "display_title": "some merge (#1)", "head_repository": {"full_name": REPO}}
    r.update(over)
    return r


def why(r, listed=()):
    return shed.verdict(r, REPO, TIPS, newest=shed.newest_base_runs([r, *listed]))


class NewestOfWorkflowLaneTests(unittest.TestCase):
    """2026-12-05: the scheduled sweep (main's copy) shed every base push run not at the branch tip. A path-filtered
    workflow is almost never at the tip, so the newest queued run of cmux-tui headless debug daemon (47504206455,
    swept at 09:43Z, no newer run until 10:28Z) and cmux VM's image roll run (47484200030) were cancelled before a
    runner took them, and both base reds stayed open with no run left to clear them."""

    def test_the_newest_run_of_a_workflow_is_kept_after_the_tip_moves(self):
        newest = base_run()
        self.assertEqual(why(newest), "keep:newest-of-workflow")
        # Another workflow's newer run, or the same workflow's on another branch, supersedes nothing.
        other = base_run(id=newest["id"] + 5, path=".github/workflows/ci.yml", name="CI",
                         created_at="2026-12-05T05:50:00Z")
        on_main = base_run(id=newest["id"] + 6, head_branch="main", created_at="2026-12-05T05:51:00Z")
        self.assertEqual(why(newest, [other, on_main]), "keep:newest-of-workflow")
        picks, counts = shed.plan([newest, other, on_main], REPO, {**TIPS, "main": "m"}, 10)
        self.assertEqual((picks, counts), ([], {"keep:newest-of-workflow": 3}))

    def test_an_older_run_of_the_same_workflow_is_shed(self):
        old = base_run()
        later = base_run(id=old["id"] + 1, created_at="2026-12-05T06:00:00Z", head_sha="later")
        self.assertEqual(why(old, [later]), "superseded-base")
        # Same created_at: the higher run id is the newer one.
        twin = base_run(id=old["id"] + 2)
        self.assertEqual(why(old, [twin]), "superseded-base")
        self.assertEqual(why(twin, [old]), "keep:newest-of-workflow")
        picks, _ = shed.plan([old, later], REPO, TIPS, 10)
        self.assertEqual([(r["id"], w) for r, w in picks], [(old["id"], "superseded-base")])
        # The tip's own run and lane branches are unchanged.
        self.assertEqual(why(base_run(head_sha="tip"), [later]), "keep:current-push")
        self.assertEqual(shed.verdict(base_run(head_branch="feature"), REPO, {"feature": "x"}), "superseded")

    def test_an_image_roll_run_is_superseded_only_by_a_newer_roll(self):
        vm = dict(name="cmux VM", path=".github/workflows/cmux-vm.yml")
        roll = base_run(id=47484200030, created_at="2026-12-05T05:30:48Z", **vm,
                        display_title="cmux-vm: image roll cloud-native-auto-984152a7-47479802589-1 first in production")
        push = base_run(id=47484300000, created_at="2026-12-05T05:40:00Z", head_sha="later", **vm)
        self.assertEqual(shed.base_lane(roll), "image-roll")
        self.assertEqual(shed.base_lane(push), "")
        self.assertEqual(why(roll, [push]), "keep:newest-of-workflow")
        newer_roll = base_run(id=47496633378, created_at="2026-12-05T07:57:38Z", head_sha="r2", **vm,
                              display_title="cmux-vm: image roll cloud-native-auto-e43aae80-47495844689-1")
        self.assertEqual(why(roll, [push, newer_roll]), "superseded-base")
        # A rollback commit is in the roll lane too, as cmux-vm.yml's concurrency group has it.
        rollback = base_run(id=47473610939, created_at="2026-12-05T03:30:18Z", **vm,
                            display_title="cmux-vm: image rollback cloud-native-auto-5780289c-47447676607-1")
        self.assertEqual(shed.base_lane(rollback), "image-roll")
        # The commit message stands in for display_title when a listing has only head_commit.
        self.assertEqual(shed.base_lane({"head_commit": {"message": roll["display_title"]}}), "image-roll")

    def test_needs_jobs_reads_an_in_progress_base_run_only_behind_a_newer_one(self):
        busy = base_run(status="in_progress")
        self.assertEqual(shed.needs_jobs([busy], REPO, TIPS, 300), [])
        later = base_run(id=busy["id"] + 1, created_at="2026-12-05T06:00:00Z", head_sha="later")
        self.assertEqual([r["id"] for r in shed.needs_jobs([busy, later], REPO, TIPS, 300)], [busy["id"]])


class BaseStartedTests(unittest.TestCase):
    """A base push run with a finished or claimed job is never shed (run 47600199172, sweep 47604199117)."""

    def test_a_finished_job_marks_the_run_started(self) -> None:
        jobs = [{"status": "completed", "conclusion": "success"}, {"status": "queued"}]
        self.assertTrue(shed.unstarted(jobs))  # the older check alone would shed it
        self.assertTrue(shed.base_started(jobs))

    def test_a_claimed_job_marks_the_run_started(self) -> None:
        self.assertTrue(shed.base_started([{"status": "queued", "runner_id": 7}]))

    def test_all_queued_and_unclaimed_is_not_started(self) -> None:
        self.assertFalse(shed.base_started([{"status": "queued"}, {"status": "queued", "steps": []}]))
        self.assertFalse(shed.base_started(None))


class PartialBranchListTests(unittest.TestCase):
    """2026-12-15: a runner's git mirror answered the sweep's ls-remote with 3 heads, and sweeps 49452027935,
    49462369415, 49464639693 and 49465969057 cancelled 223, 288, 138 and 125 runs as branch-gone, most at their open
    pull request's head (cmux#77345's private-names, pr router and cmux-next runs at 04:25:44Z)."""

    def pr_run(self, **over):
        r = {"id": 49459209196, "status": "queued", "run_attempt": 1, "event": "pull_request",
             "head_branch": "lane/browser-toolbar-pinned-last", "head_sha": "36b4630f04", "name": "private-names",
             "path": ".github/workflows/private-names.yml", "created_at": "2026-12-15T03:58:00Z",
             "head_repository": {"full_name": "manaflow-ai/cmux"}}
        r.update(over)
        return r

    def test_three_heads_is_not_the_branch_list(self):
        mirror = {"main": "a", "feat-cmux-next": "b", "nightly-next": "c"}
        self.assertIn("3 heads", shed.tips_incomplete(mirror))
        # What the sweep did with it: the open pull request's run at its head read as branch-gone.
        self.assertEqual(shed.verdict(self.pr_run(), "manaflow-ai/cmux", mirror), "branch-gone")

    def test_a_list_missing_a_base_branch_is_partial(self):
        tips = {f"lane/{i}": "x" for i in range(2000)}
        self.assertIn("feat-cmux-next", shed.tips_incomplete(dict(tips, main="a")))
        self.assertEqual(shed.tips_incomplete(dict(tips, main="a", **{"feat-cmux-next": "b"})), "")

    def test_a_partial_list_sheds_nothing(self):
        mirror = {"main": "a", "feat-cmux-next": "b", "nightly-next": "c"}

        class FakeGitHub:
            calls = 0
            remaining = limit = None
            limited = None

            def __init__(self, *_a):
                self.cancelled = []

            def branch_tips(self):
                return mirror

            def queued_runs(self, *_a, **_k):  # never reached: a partial list stops the sweep first
                raise AssertionError("listed runs on a partial branch list")

            def cancel(self, run_id):
                self.cancelled.append(run_id)

        from unittest import mock
        env = {"GH_REPO": "manaflow-ai/cmux", "GH_TOKEN": "x", "GITHUB_STEP_SUMMARY": ""}
        with mock.patch.dict(shed.os.environ, env), mock.patch.object(shed, "GitHub", FakeGitHub):
            self.assertEqual(shed.main([]), 0)

    def test_ls_remote_ignores_runner_git_config(self):
        text = SCRIPT.read_text(encoding="utf-8")
        body = text[text.index("def branch_tips"):text.index("def summary_line")]
        self.assertIn('"GIT_CONFIG_NOSYSTEM": "1"', body)
        self.assertIn('"GIT_CONFIG_GLOBAL": os.devnull', body)
        self.assertIn("cwd=tempfile.gettempdir()", body)

    def test_branch_gone_is_confirmed_on_github_before_the_cancel(self):
        text = SCRIPT.read_text(encoding="utf-8")
        loop = text[text.index("for run, why in picks:"):]
        self.assertLess(loop.index("gh.branch_exists(branch)"), loop.index("gh.cancel(run[\"id\"])"))


class StartedBaseRunReadsTests(unittest.TestCase):
    """2026-12-15: sweep 49605854870 spent 171 calls of the repository's shared GITHUB_TOKEN hour (about 1,000 an
    hour at six sweeps) and cancelled nothing. 165 were GET .../runs/ID/jobs: each of its 78 superseded-base candidates
    was read twice in a row (once for unstarted(), once for base_started()), and 75 of them were base push runs that
    had already started, so every later sweep read them twice again. A started base push run is never shed
    (base_started() only grows), so one read per candidate is enough, and a run once read as started needs no read."""

    TIPS = dict({f"lane/{i}": "x" for i in range(1000)}, main="m", **{"feat-cmux-next": "newer-tip"})

    def started_runs(self, n):
        return [base_run(id=1000 + i, path=".github/workflows/ci.yml", name="CI", head_sha=f"old{i}",
                         created_at=f"2026-12-15T17:{i % 60:02d}:00Z") for i in range(n)] + [
            base_run(id=9999, path=".github/workflows/ci.yml", name="CI", head_sha="newer-tip",
                     created_at="2026-12-15T18:00:00Z")]

    STARTED = [{"status": "completed", "runner_id": 7, "steps": [{"name": "x"}], "name": "gate"},
               {"status": "queued", "runner_id": 0, "steps": [], "name": "build"}]

    def sweep(self, runs, started_file, jobs=STARTED):
        tips = self.TIPS

        class FakeGitHub:
            reads: list[int] = []
            cancelled: list[int] = []
            remaining = limit = None
            limited = None

            def __init__(self, *_a):
                self.calls = 0

            def branch_tips(self):
                return tips

            def queued_runs(self, _since, _until, status="queued"):
                return [r for r in runs if r["status"] == status], 0

            def can_spend_on_reads(self, _pct):
                return True

            def run_jobs(self, run_id):
                FakeGitHub.reads.append(run_id)
                self.calls += 1
                return [dict(job) for job in jobs]

            def cancel(self, run_id):
                FakeGitHub.cancelled.append(run_id)

        from unittest import mock
        env = {"GH_REPO": REPO, "GH_TOKEN": "x", "GITHUB_STEP_SUMMARY": "", "SHED_STARTED_FILE": started_file}
        with mock.patch.dict(shed.os.environ, env), mock.patch.object(shed, "GitHub", FakeGitHub), \
                mock.patch.object(shed.time, "sleep"):
            self.assertEqual(shed.main([]), 0)
        return FakeGitHub.reads, FakeGitHub.cancelled

    def test_a_started_base_run_costs_one_read_then_none(self):
        import tempfile
        runs = self.started_runs(78)
        with tempfile.TemporaryDirectory() as tmp:
            started = str(Path(tmp) / "started.json")
            reads, cancelled = self.sweep(runs, started)
            self.assertEqual(cancelled, [])  # what it checks is unchanged: a started base push run is kept
            self.assertEqual(len(reads), 78)  # one read per candidate (was 156: two in a row each)
            reads, cancelled = self.sweep(runs, started)
            self.assertEqual((reads, cancelled), ([], []))  # the next sweep reads none of them again (was 156)

    def test_an_unstarted_base_run_is_still_read_right_before_its_cancel(self):
        import tempfile
        r = base_run(id=1, path=".github/workflows/ci.yml", name="CI", head_sha="old")
        later = base_run(id=2, path=".github/workflows/ci.yml", name="CI", head_sha="newer-tip",
                         created_at="2026-12-15T18:00:00Z")
        with tempfile.TemporaryDirectory() as tmp:
            reads, cancelled = self.sweep([r, later], str(Path(tmp) / "started.json"),
                                          [{"status": "queued", "runner_id": 0, "steps": []}])
        self.assertEqual((reads, cancelled), ([1], [1]))


if __name__ == "__main__":
    unittest.main()
