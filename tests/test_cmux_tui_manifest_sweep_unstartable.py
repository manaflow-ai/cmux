"""The manifest sweep never re-runs a run that started no jobs, and stays green for it.

2026-12-06: cmux#75631 put timeout-minutes on a job that calls a reusable workflow, so GitHub could not parse
cmux-tui-artifacts.yml and every feat-cmux-next push run until #75721 started 0 jobs. Those commits' trees were
published later (the same tree key), so the sweep found tree-commit markers with no manifest and asked GitHub to
re-run their runs. GitHub answered "cannot be rerun; its workflow file may be broken", and the sweep failed its job
on the first green tree-publisher run after the fix (run 47671249050, job "re-run the runs of commits whose manifest
is missing"). A dispatch at such a commit reads the same broken file, so nothing can write that manifest; the
readers fall back to the newest published tree, as for a coalesced run.
"""
from __future__ import annotations

import io
import json
import subprocess
import sys
import unittest
import unittest.mock
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import cmux_tui_manifest_sweep as sweep_mod  # noqa: E402

REV = "70e35bf3b03b" + "0" * 28
RUN = {"id": 47671048734, "status": "completed", "conclusion": "failure", "run_attempt": 1, "head_sha": REV}


def status(url: str) -> int:
    return 404 if url.endswith("/manifest.json") else 200


class UnstartableRunTests(unittest.TestCase):
    def run_sweep(self, **kw):
        reruns: list[int] = []
        out = io.StringIO()
        with redirect_stdout(out):
            result = sweep_mod.sweep([REV], adopts=lambda rev: True, status=status, find_run=lambda rev: RUN,
                                     rerun=lambda run_id: reruns.append(run_id) or False, **kw)
        return result, reruns, out.getvalue()

    def test_a_run_that_started_no_jobs_is_not_rerun_and_is_no_problem(self):
        (rerun_commits, problems), reruns, out = self.run_sweep(started_no_jobs=lambda run_id: True)
        self.assertEqual((rerun_commits, problems, reruns), ([], [], []))
        self.assertIn("started no jobs", out)

    def test_a_run_with_jobs_is_still_rerun_and_a_refusal_only_warns(self):
        # A refused re-run no longer fails the sweep: its red run was itself re-run (48756431360, 48757528473).
        (rerun_commits, problems), reruns, out = self.run_sweep(started_no_jobs=lambda run_id: False)
        self.assertEqual(reruns, [RUN["id"]])
        self.assertEqual(problems, [])
        self.assertIn(f"could not re-run run {RUN['id']} of {REV[:12]}", out)

    def test_a_run_that_failed_the_same_way_twice_is_not_rerun(self):
        (rerun_commits, problems), reruns, out = self.run_sweep(started_no_jobs=lambda run_id: False,
                                                                same_failure=lambda run: "SAME_SIGNATURE_TWICE")
        self.assertEqual((reruns, problems), ([], []))
        self.assertIn("SAME_SIGNATURE_TWICE", out)

    def test_main_reads_a_runs_jobs_once_for_both_checks(self):
        calls: list[tuple[str, ...]] = []

        def gh(*args: str):
            calls.append(args)
            if "/jobs?" in args[-1]:
                return subprocess.CompletedProcess(args, 0, json.dumps({"jobs": []}), "")
            return subprocess.CompletedProcess(args, 0, json.dumps({"workflow_runs": [RUN]}), "")

        with unittest.mock.patch.object(sweep_mod.handoff, "_gh", gh), \
                unittest.mock.patch.object(sweep_mod, "git_revs", lambda window, branch: [REV]), \
                unittest.mock.patch.object(sweep_mod, "adopts", lambda rev: True), \
                unittest.mock.patch.object(sweep_mod, "cdn_status", status), \
                unittest.mock.patch.object(sweep_mod.handoff, "rerun_manifest",
                                           side_effect=AssertionError("must not re-run")), \
                unittest.mock.patch.dict("os.environ", {"GH_TOKEN": "x"}), redirect_stdout(io.StringIO()):
            self.assertEqual(sweep_mod.main(["--repo", "manaflow-ai/cmux"]), 0)
        self.assertEqual(sum("/jobs?" in c[-1] for c in calls), 1)


if __name__ == "__main__":
    unittest.main()
