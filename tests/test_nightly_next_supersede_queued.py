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
