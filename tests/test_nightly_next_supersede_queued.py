#!/usr/bin/env python3
"""nightly_next_supersede_queued.py cancels only a proven-useless older nightly-next run, never one past its signer."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import nightly_next_supersede_queued as sq  # noqa: E402

NEW, OLD, SIDE = "c" * 40, "a" * 40, "d" * 40
ME = {"id": 900, "head_sha": NEW, "created_at": "2026-12-09T05:00:00Z"}


def run(rid, sha=OLD, **over):
    base = {"id": rid, "head_sha": sha, "head_branch": "nightly-next", "path": ".github/workflows/nightly.yml",
            "run_attempt": 1, "event": "push", "display_title": "x", "created_at": "2026-12-09T04:00:00Z",
            "status": "queued"}
    return {**base, **over}


def job(name, status="completed", conclusion="success"):
    return {"name": name, "status": status, "conclusion": None if status != "completed" else conclusion}


# Run 48231023265 at 06:30Z: control jobs done, admission waiting 100 min.
WAITING_IN_ADMISSION = [job("decide"), job("resolve-nightly-cmux-tui-client"), job("nightly App Store shelf"),
                        job("admit-nightly-next-source", "in_progress"), job("nightly-next-one", "completed", "skipped")]
# Runs 48190382536, 48204019097, 48205583279: published hours ago, open only on a never-started prebuild.
STALE_PREBUILD = [job("decide"), job("admit-nightly-next-source"), job("pick-nightly-next-signer"),
                  job("nightly-next-one"), job("nightly-next-prebuild", "queued")]
SIGNING = [job("decide"), job("admit-nightly-next-source"), job("pick-nightly-next-signer"),
           job("nightly-next-one", "in_progress")]
PREBUILDING = [job("decide"), job("pick-nightly-next-signer"), job("nightly-next-prebuild", "in_progress"),
               job("nightly-next-one", "queued")]
LIVE_VARIANT = [job("nightly-next-one"), job("sign-live-code-variant", "in_progress")]


class FakeApi:
    def __init__(self, runs, jobs=None, contained=(OLD, NEW), moves=None):
        self.runs = {r["id"]: r for r in runs}
        self.job_lists = jobs or {}
        self.contained = set(contained)
        self.moves = dict(moves or {})  # run id -> job list on the second read
        self.reads = {}
        self.cancelled = []

    def open_runs(self):
        return list(self.runs.values())

    def run(self, rid):
        return dict(self.runs[rid])

    def jobs(self, rid):
        self.reads[rid] = self.reads.get(rid, 0) + 1
        if self.reads[rid] > 1 and rid in self.moves:
            return self.moves[rid]
        return self.job_lists.get(rid, [])

    def contains(self, older, newer):
        return older in self.contained

    def cancel(self, rid):
        self.cancelled.append(rid)


class SupersedeTests(unittest.TestCase):
    def go(self, api, mode="on"):
        lines = []
        done = sq.supersede(api, ME, mode=mode, log=lines.append)
        return done, "\n".join(lines)

    def test_the_0630z_starvation_shape(self):
        api = FakeApi(
            [run(1, status="in_progress"), run(2, status="queued"), run(3, status="in_progress"),
             run(4, status="in_progress"), run(5, status="in_progress"),
             run(6, status="pending", event="workflow_dispatch", display_title="Retry nightly-next (1 of 2)")],
            jobs={1: WAITING_IN_ADMISSION, 2: STALE_PREBUILD, 3: SIGNING, 4: PREBUILDING, 5: LIVE_VARIANT, 6: []},
        )
        done, log = self.go(api)
        self.assertEqual(done, [1, 2, 6])
        self.assertIn("job nightly-next-one already started", log)
        self.assertIn("job nightly-next-prebuild already started", log)
        self.assertIn("other work is still open", log)

    def test_a_run_that_moves_on_while_read_is_kept(self):
        api = FakeApi([run(1, status="in_progress")], jobs={1: WAITING_IN_ADMISSION}, moves={1: SIGNING})
        done, log = self.go(api)
        self.assertEqual(done, [])
        self.assertIn("moved on", log)

    def test_only_proven_superseded_build_runs(self):
        runs = [
            run(1, sha=SIDE),  # not contained: a diverged or newer commit
            run(2, created_at="2026-12-09T06:00:00Z"),  # newer than this run
            run(3, run_attempt=2),  # a re-run asked for by hand
            run(4, event="workflow_dispatch",
                display_title="Finish a published nightly-next build (release, deltas, notes, PR comments)"),
            run(5, head_branch="main"),
            run(900, sha=NEW),  # this run
        ]
        done, log = self.go(FakeApi(runs))
        self.assertEqual(done, [])
        for why in ("does not contain", "created after", "asked for by hand", "not a loop retry", "not nightly.yml"):
            self.assertIn(why, log)

    def test_a_read_failure_keeps_the_run(self):
        api = FakeApi([run(1)])
        api.contains = lambda *_: (_ for _ in ()).throw(RuntimeError("502"))
        done, log = self.go(api)
        self.assertEqual(done, [])
        self.assertIn("no proof (RuntimeError)", log)

    def test_dry_mode_cancels_nothing(self):
        api = FakeApi([run(1)])
        done, log = self.go(api, mode="dry")
        self.assertEqual((done, api.cancelled), ([], []))
        self.assertIn("dry: would cancel run 1", log)


def build(status="in_progress", conclusion="success", at=None):
    """nightly-next-build with its steps; at: the index (0 to 2) of the step in progress, around BUILD_TREE_STEP."""
    names = ["Fetch the Chromium engine", sq.BUILD_TREE_STEP, "Compute Xcode compilation cache key"]
    if status == "completed":
        steps = [{"name": n, "status": "completed", "conclusion": "success"} for n in names]
    else:
        steps = [{"name": n, "status": "completed" if i < at else "in_progress" if i == at else "pending"}
                 for i, n in enumerate(names)]
    return {**job(sq.BUILD, status, conclusion), "steps": steps}


# Run 49199572369 (2026-12-14 02:36Z) as it stood before its build: every pass since Dec 13 kept such a run with
# "job nightly-handoff-gate / nightly-handoff-gate already started".
DEC14_PRE = [job("nightly-handoff-gate / nightly-handoff-gate"), job("decide"), job("runner-preflight"),
             job("supersede-queued-nightly-next"), job("pick-nightly-build-runner"),
             job("nightly webview checks before the signer"), job("resolve-nightly-cmux-tui-client"),
             job("macos-matrix-due"), job("nightly App Store shelf", "in_progress"), job("admit-nightly-next-source"),
             job("nightly-next checks before the signer"), job("fixit-handoff"),
             job("nightly-next-one", "queued")]
NEWER = "2026-12-09T04:30:00Z"


class RealDec14Jobs(unittest.TestCase):
    def go(self, runs, jobs):
        lines = []
        api = FakeApi(runs, jobs=jobs)
        done = sq.supersede(api, ME, mode="on", log=lines.append)
        return done, "\n".join(lines)

    def test_a_reusable_workflow_job_is_matched_by_its_caller(self):
        self.assertEqual(sq.caller(job("nightly-handoff-gate / nightly-handoff-gate")), "nightly-handoff-gate")
        done, _ = self.go([run(1, status="in_progress")], {1: DEC14_PRE})
        self.assertEqual(done, [1])

    def test_a_packed_dmg_kit_holds_nothing(self):
        # Run 49702289267 (2026-12-16 02:31Z) at the 02:42Z pass of run 49703518477: its kit was packed and its build
        # waited for the one builder until 02:59Z. The pass kept it with "job pack-nightly-dmg-kit already started".
        waiting = DEC14_PRE[:-1] + [job("pack-nightly-dmg-kit"), job(sq.BUILD, "queued"), job("nightly-next-one", "queued")]
        done, log = self.go([run(1, status="in_progress")], {1: waiting})
        self.assertEqual(done, [1], log)
        building = DEC14_PRE[:-1] + [job("pack-nightly-dmg-kit"), build(at=2), job("nightly-next-one", "queued")]
        done, log = self.go([run(1, status="in_progress")], {1: building})
        self.assertEqual(done, [])
        self.assertIn("job nightly-next-build already started", log)

    def test_a_build_before_the_tree_step_holds_nothing(self):
        done, _ = self.go([run(1, status="in_progress")], {1: DEC14_PRE + [build(at=0)]})
        self.assertEqual(done, [1])

    def test_a_tree_step_in_progress_may_hold_the_lease(self):
        # The step can take the lease before GitHub shows its status change; no lease receipt, so keep the run.
        done, log = self.go([run(1, status="in_progress")], {1: DEC14_PRE + [build(at=1)]})
        self.assertEqual(done, [])
        self.assertIn("job nightly-next-build already started", log)

    def test_a_build_that_reaches_the_tree_step_between_reads_is_kept(self):
        api = FakeApi([run(1, status="in_progress")], jobs={1: DEC14_PRE + [build(at=0)]},
                      moves={1: DEC14_PRE + [build(at=1)]})
        lines = []
        self.assertEqual(sq.supersede(api, ME, mode="on", log=lines.append), [])
        self.assertIn("moved on", "\n".join(lines))

    def test_a_build_past_the_tree_step_keeps_the_run(self):
        done, log = self.go([run(1, status="in_progress")], {1: DEC14_PRE + [build(at=2)]})
        self.assertEqual(done, [])
        self.assertIn("job nightly-next-build already started", log)

    def test_a_build_with_no_tree_step_proves_nothing(self):
        bare = {**job(sq.BUILD, "in_progress"), "steps": [{"name": "Build nightly app (Release)", "status": "in_progress"}]}
        done, _ = self.go([run(1, status="in_progress")], {1: DEC14_PRE + [bare]})
        self.assertEqual(done, [])

    def test_a_waiting_build_this_run_does_not_contain_is_kept(self):
        done, log = self.go([run(1, sha=SIDE, status="in_progress")], {1: DEC14_PRE + [build(at=0)]})
        self.assertEqual(done, [])
        self.assertIn("does not contain", log)


class StaleSignerWait(unittest.TestCase):
    """Run 49145974147's signer job waited 41.5 min, then signed a build that run 49146661380 had already replaced."""

    BUILT_WAITING = DEC14_PRE[:-1] + [job("pick-nightly-next-signer"), build("completed"), job("nightly-next-one", "queued")]

    def go(self, runs, jobs):
        lines = []
        api = FakeApi(runs, jobs=jobs)
        done = sq.supersede(api, ME, mode="on", log=lines.append)
        return done, "\n".join(lines)

    def test_a_signer_wait_behind_a_newer_build_is_cancelled(self):
        newer = self.BUILT_WAITING
        done, _ = self.go([run(1, status="in_progress"), run(2, sha=NEW, created_at=NEWER, status="in_progress")],
                          {1: self.BUILT_WAITING, 2: newer})
        self.assertEqual(done, [1])

    def test_a_replacement_that_fails_before_the_final_read_keeps_the_old_build(self):
        failed = self.BUILT_WAITING[:-1] + [job("nightly-next-one", "completed", "failure")]
        cancelled = self.BUILT_WAITING[:-1] + [job("nightly-next-one", "completed", "cancelled")]
        for later in (failed, cancelled):
            with self.subTest(later=later[-1]["conclusion"]):
                api = FakeApi([run(1, status="in_progress"), run(2, sha=NEW, created_at=NEWER, status="in_progress")],
                              jobs={1: self.BUILT_WAITING, 2: self.BUILT_WAITING}, moves={2: later})
                lines = []
                self.assertEqual(sq.supersede(api, ME, mode="on", log=lines.append), [])
                self.assertIn("kept run 1", "\n".join(lines))
                self.assertGreaterEqual(api.reads[2], 2)  # the replacement was read again for the final decision

    def test_no_newer_build_keeps_the_signer_wait(self):
        still_building = DEC14_PRE + [build(at=2)]
        done, log = self.go([run(1, status="in_progress"), run(2, sha=NEW, created_at=NEWER, status="in_progress")],
                            {1: self.BUILT_WAITING, 2: still_building})
        self.assertEqual(done, [])
        self.assertIn("no newer build that contains it", log)

    def test_a_newer_build_that_does_not_contain_it_keeps_it(self):
        done, _ = self.go([run(1, sha=SIDE, status="in_progress"),
                           run(2, sha=NEW, created_at=NEWER, status="in_progress")],
                          {1: self.BUILT_WAITING, 2: self.BUILT_WAITING})
        self.assertEqual(done, [])

    def test_a_newer_run_whose_signing_failed_proves_nothing(self):
        failed = self.BUILT_WAITING[:-1] + [job("nightly-next-one", "completed", "failure")]
        done, _ = self.go([run(1, status="in_progress"), run(2, sha=NEW, created_at=NEWER, status="in_progress")],
                          {1: self.BUILT_WAITING, 2: failed})
        self.assertEqual(done, [])

    def test_an_older_run_proves_nothing(self):
        done, _ = self.go([run(1, status="in_progress"),
                           run(2, sha=SIDE, created_at="2026-12-09T03:00:00Z", status="in_progress")],
                          {1: self.BUILT_WAITING, 2: self.BUILT_WAITING})
        self.assertEqual(done, [])

    def test_a_started_signer_or_hedge_keeps_the_run(self):
        for extra in (job("nightly-next-one", "in_progress"), job("nightly-next-hedge", "in_progress")):
            with self.subTest(extra=extra["name"]):
                jobs = self.BUILT_WAITING[:-1] + [extra] + ([job("nightly-next-one", "queued")]
                                                             if extra["name"] != "nightly-next-one" else [])
                done, _ = self.go([run(1, status="in_progress"),
                                   run(2, sha=NEW, created_at=NEWER, status="in_progress")],
                                  {1: jobs, 2: self.BUILT_WAITING})
                self.assertEqual(done, [])


class GhRetry(unittest.TestCase):
    """A budget refusal or 5xx on the first read keeps gh's words and is tried again; it no longer ends the pass."""

    def load(self):
        import importlib.util, pathlib
        path = pathlib.Path(__file__).resolve().parents[1] / "scripts/ci/nightly_next_supersede_queued.py"
        spec = importlib.util.spec_from_file_location("nnsq_retry", path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_a_failed_read_is_tried_again_and_the_error_names_gh_stderr(self):
        import subprocess, types
        mod = self.load()
        calls = []

        def run(cmd, **kw):
            calls.append(cmd)
            if len(calls) < 3:
                raise subprocess.CalledProcessError(1, cmd, output="", stderr="gh: API budget spent (HTTP 403)")
            return types.SimpleNamespace(stdout='{"id": 1}')

        sleeps = []
        self.assertEqual(mod.gh(["x"], run=run, sleep=sleeps.append), {"id": 1})
        self.assertEqual(len(calls), 3)
        self.assertEqual(sleeps, [3, 10])

        def always(cmd, **kw):
            raise subprocess.CalledProcessError(4, cmd, output="", stderr="HTTP 502 bad gateway")

        with self.assertRaises(mod.GhError) as caught:
            mod.gh(["x"], run=always, sleep=lambda s: None)
        self.assertIn("HTTP 502 bad gateway", str(caught.exception))


class ReadToken(unittest.TestCase):
    """Run 48981756705: the job token's budget was spent, so reads go on the pool token and the cancel stays on the job's."""

    def test_reads_use_the_read_token_and_the_cancel_the_job_token(self):
        calls = []

        def call(args, token=None):
            calls.append((args[0], token))
            return {"id": 1}

        api = sq.Api("o/r", call=call, read_token="pool")
        api.run(1)
        api.cancel(1)
        self.assertEqual(calls, [("repos/o/r/actions/runs/1", "pool"), ("-X", None)])

    def test_a_refused_read_token_falls_back_to_the_job_token(self):
        calls = []

        def call(args, token=None):
            calls.append(token)
            if token:
                raise sq.GhError("gh api exited 1: HTTP 401")
            return {"id": 1}

        self.assertEqual(sq.Api("o/r", call=call, read_token="pool").run(1), {"id": 1})
        self.assertEqual(calls, ["pool", None])
        calls.clear()
        sq.Api("o/r", call=call).run(1)
        self.assertEqual(calls, [None])

    def test_gh_sets_gh_token_only_when_given(self):
        import types
        envs = []

        def run(cmd, **kw):
            envs.append(kw["env"].get("GH_TOKEN"))
            return types.SimpleNamespace(stdout="{}")

        sq.gh(["x"], token="pool", run=run)
        self.assertEqual(envs[-1], "pool")


if __name__ == "__main__":
    unittest.main()
