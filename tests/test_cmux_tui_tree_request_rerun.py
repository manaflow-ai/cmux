#!/usr/bin/env python3
"""A tree request re-runs only what it must: a coalesced run in full, a failed run's failed jobs, and stops at 3.

efficiency-scout, 2026-11-21 22:37Z: "Make re-runs go through the coalescing too, or cap automatic re-runs of these
legs." On 2026-11-21 cmux-tui-tree-request.yml re-ran failed runs in full, rebuilding legs that had passed, up to
attempt 4. 2026-11-23 and 11-24, while feat-cmux-next did not compile, attempts 2 and 3 rebuilt every leg and failed
on the same rustc error: a run whose build leg failed to compile is not re-run (compile-error).
2026-12-09: a stopped run whose build leg never got a runner re-runs in full (never-started): a failed-jobs re-run keeps
the runner label its plan job chose at the earlier attempt, so the leg queues on that label again.

Run: python3 tests/test_cmux_tui_tree_request_rerun.py
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "cmux_tui_tree_request_rerun.py"
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-tree-request.yml"
sys.path.insert(0, str(SCRIPT.parent))
import cmux_tui_tree_request_rerun as rerun  # noqa: E402


class DecideTest(unittest.TestCase):
    def test_a_coalesced_run_reruns_in_full(self) -> None:
        # Its builds skipped and it succeeded: only a full re-run (attempt > 1 runs past the coalescing) builds it.
        for attempt in (1, 2, 5):
            self.assertEqual(rerun.decide(attempt, "success"), "full")

    def test_a_failed_run_reruns_only_its_failed_jobs(self) -> None:
        for conclusion in ("failure", "cancelled", "timed_out", "startup_failure"):
            for attempt in (1, 2):
                with self.subTest(conclusion=conclusion, attempt=attempt):
                    self.assertEqual(rerun.decide(attempt, conclusion), "failed-jobs")

    def test_three_failed_attempts_stop(self) -> None:
        for attempt in (3, 4, 17):
            self.assertEqual(rerun.decide(attempt, "failure"), "cap")
        self.assertEqual(rerun.MAX_ATTEMPTS, 3)

    def test_cli(self) -> None:
        out = subprocess.run([sys.executable, str(SCRIPT), "--attempt", "2", "--conclusion", "FAILURE"],
                             capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stdout.strip()
        self.assertEqual(out, "failed-jobs")


LEG = "build-linux / build x86_64-unknown-linux-musl"
E0599 = ("2026-11-23T20:45:31.0255786Z error[E0599]: no method named `lock_or_recover` found for struct `ChatLocks`\n"
         "2026-11-23T20:45:31.0263638Z error: could not compile `acpmux` (lib) due to 1 previous error\n")


def fake_api(jobs, logs):
    calls = []

    def api(path):
        calls.append(path)
        if path.endswith("/jobs?filter=latest&per_page=100"):
            return json.dumps({"jobs": jobs})
        return logs.get(path.rsplit("/", 2)[-2])
    return api, calls


class CompileErrorTest(unittest.TestCase):
    def test_a_leg_that_did_not_compile(self):
        api, calls = fake_api([{"id": 7, "name": LEG, "conclusion": "failure", "steps": []}], {"7": E0599})
        self.assertTrue(rerun.failed_on_compile_error("o/r", "5", api))
        self.assertEqual(calls, ["repos/o/r/actions/runs/5/jobs?filter=latest&per_page=100", "repos/o/r/actions/jobs/7/logs"])

    def test_no_evidence_reruns_as_before(self):
        api, _ = fake_api([{"id": 7, "name": LEG, "conclusion": "failure", "steps": []}], {"7": "runner lost"})
        self.assertFalse(rerun.failed_on_compile_error("o/r", "5", api))
        self.assertFalse(rerun.failed_on_compile_error("o/r", "5", lambda path: None))
        self.assertFalse(rerun.failed_on_compile_error("o/r", "5", lambda path: "not json"))

    def test_without_the_run_in_the_environment_nothing_is_read(self):
        # An older request workflow sets no RUN_ID: the decision is the attempt and conclusion alone.
        env = {k: v for k, v in os.environ.items() if k not in ("RUN_ID", "REPOSITORY")}
        out = subprocess.run([sys.executable, str(SCRIPT), "--attempt", "1", "--conclusion", "failure"],
                             capture_output=True, text=True, check=True, env=env, stdin=subprocess.DEVNULL).stdout.strip()
        self.assertEqual(out, "failed-jobs")

    def test_cli_reads_the_run_from_the_environment(self):
        with tempfile.TemporaryDirectory() as tmp:
            gh = Path(tmp, "gh")
            gh.write_text("#!/bin/sh\ncase \"$2\" in\n  */jobs\\?*) printf '%s' '"
                          + json.dumps({"jobs": [{"id": 7, "name": LEG, "conclusion": "failure"}]})
                          + "' ;;\n  */logs) printf '%s' 'error[E0062]: x\nerror: could not compile `acpmux`' ;;\n"
                          "  *) exit 1 ;;\nesac\n")
            gh.chmod(0o755)
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "REPOSITORY": "o/r", "RUN_ID": "5"}
            for attempt, conclusion, want in ((1, "failure", "compile-error"), (2, "cancelled", "compile-error"),
                                              (1, "success", "full"), (3, "failure", "cap")):
                out = subprocess.run([sys.executable, str(SCRIPT), "--attempt", str(attempt), "--conclusion", conclusion],
                                     capture_output=True, text=True, check=True, env=env, stdin=subprocess.DEVNULL).stdout.strip()
                self.assertEqual(out, want, (attempt, conclusion))


# Release run 48411368153 (2026-12-09 22:10Z) requested tree 0a522a6d for ab37efdb4 and waited 45 min. The request
# re-ran its coalesced run 48411106612 in full (attempt 2, 22:11Z); "select binary targets" sent the legs to
# cmux-owned-build-x64, where they queued until the run was cancelled at 22:51Z, no runner ever named. The next request
# re-ran its failed jobs (attempt 3, 23:09Z): the select jobs were kept, so the legs took cmux-owned-build-x64 again
# while fresh runs went to CI_OVERFLOW_LINUX_L, and they started at 02:31Z and 03:18Z. Its tree was never published
# for the release. These are that attempt's job records (trimmed).
NEVER_STARTED = [
    {"id": 148709945909, "name": "build-linux / select binary targets", "conclusion": "success",
     "runner_name": "pool-host-1-el-89dbdfc1", "steps": [{}]},
    {"id": 148710352149, "name": "build-linux / build aarch64-unknown-linux-musl", "conclusion": "cancelled",
     "runner_name": "", "runner_id": 0, "steps": []},
    {"id": 148710352163, "name": "build-linux / build x86_64-unknown-linux-musl", "conclusion": "cancelled",
     "runner_name": "", "runner_id": 0, "steps": []},
    {"id": 148710436863, "name": "build / build aarch64-apple-darwin", "conclusion": "cancelled",
     "runner_name": None, "runner_id": 0, "steps": []},
    {"id": 148734722180, "name": "publish tree-addressed cmux-tui", "conclusion": "cancelled", "runner_name": None,
     "steps": []},
]


class NeverStartedTest(unittest.TestCase):
    def test_48411106612_shape_legs_that_never_got_a_runner(self):
        self.assertEqual(rerun.never_started_legs(NEVER_STARTED), [
            "build-linux / build aarch64-unknown-linux-musl", "build-linux / build x86_64-unknown-linux-musl",
            "build / build aarch64-apple-darwin"])

    def test_a_leg_that_ran_is_kept(self):
        # A leg a runner took and that failed or timed out keeps the failed-jobs re-run: the passed legs are not rebuilt.
        ran = [{"name": LEG, "conclusion": c, "runner_name": "pool-host-2-el-1d44f55f", "steps": [{}]}
               for c in ("failure", "cancelled", "timed_out")]
        self.assertEqual(rerun.never_started_legs(ran), [])
        self.assertEqual(rerun.never_started_legs([{"name": LEG, "conclusion": "success", "runner_name": ""}]), [])
        self.assertEqual(rerun.never_started_legs([{"name": LEG, "conclusion": "skipped", "runner_name": ""}]), [])

    def test_48411106612_shape_reruns_in_full(self):
        # Before: failed-jobs (attempt 3 queued on the stale label for 3 h 20 min). After: full, so the select jobs
        # read the runner routing again.
        api, _ = fake_api(NEVER_STARTED, {})
        self.assertEqual(rerun.rerun_kind("o/r", "48411106612", 2, "cancelled", api), "full")
        api, _ = fake_api(NEVER_STARTED, {})
        self.assertEqual(rerun.rerun_kind("o/r", "48411106612", 3, "cancelled", api), "cap")

    def test_compile_error_still_wins_and_no_evidence_keeps_failed_jobs(self):
        jobs = NEVER_STARTED + [{"id": 7, "name": "build / build x86_64-apple-darwin", "conclusion": "failure",
                                 "runner_name": "r", "steps": [{}]}]
        api, _ = fake_api(jobs, {"7": E0599})
        self.assertEqual(rerun.rerun_kind("o/r", "5", 1, "failure", api), "compile-error")
        self.assertEqual(rerun.rerun_kind("o/r", "5", 1, "failure", lambda path: None), "failed-jobs")
        api, _ = fake_api([{"id": 7, "name": LEG, "conclusion": "failure", "runner_name": "r", "steps": [{}]}],
                          {"7": "runner lost"})
        self.assertEqual(rerun.rerun_kind("o/r", "5", 1, "failure", api), "failed-jobs")

    def test_the_job_page_is_read_once(self):
        api, calls = fake_api(NEVER_STARTED, {})
        rerun.rerun_kind("o/r", "5", 2, "cancelled", api)
        self.assertEqual(calls, ["repos/o/r/actions/runs/5/jobs?filter=latest&per_page=100"])

    def test_cli_reruns_a_never_started_run_in_full(self):
        with tempfile.TemporaryDirectory() as tmp:
            gh = Path(tmp, "gh")
            gh.write_text("#!/bin/sh\ncase \"$2\" in\n  */jobs\\?*) printf '%s' '"
                          + json.dumps({"jobs": NEVER_STARTED}) + "' ;;\n  *) exit 1 ;;\nesac\n")
            gh.chmod(0o755)
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "REPOSITORY": "o/r", "RUN_ID": "5"}
            out = subprocess.run([sys.executable, str(SCRIPT), "--attempt", "2", "--conclusion", "cancelled"],
                                 capture_output=True, text=True, check=True, env=env, stdin=subprocess.DEVNULL).stdout.strip()
            self.assertEqual(out, "full")


class WiringTest(unittest.TestCase):
    def setUp(self) -> None:
        job = yaml.safe_load(WORKFLOW.read_text())["jobs"]["request"]
        self.step = next(s for s in job["steps"] if s.get("id") == "request")["run"]
        self.sparse = next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))["with"]["sparse-checkout"]

    def test_the_request_asks_the_script_with_the_runs_attempt_and_conclusion(self) -> None:
        self.assertIn('\\(.run_attempt)\\t\\(.conclusion // "")', self.step)
        self.assertIn("read -r run_id run_status run_url run_attempt run_conclusion", self.step)
        self.assertIn("scripts/ci/cmux_tui_tree_request_rerun.py", self.step)
        self.assertIn("scripts/ci", self.sparse)

    def test_each_decision_takes_its_own_endpoint(self) -> None:
        self.assertIn('actions/runs/$run_id/rerun-failed-jobs"', self.step.split("failed-jobs)", 1)[1].split(";;")[0])
        self.assertIn('actions/runs/$run_id/rerun"', self.step.split("full)", 1)[1].split(";;")[0])
        cap = self.step.split("cap)", 1)[1].split(";;")[0]
        self.assertIn("exit 1", cap)
        self.assertNotIn("gh api", cap)
        compile_error = self.step.split("compile-error)", 1)[1].split(";;")[0]
        self.assertIn('report failed "$run_url"', compile_error)
        self.assertIn("exit 1", compile_error)
        self.assertNotIn("gh api", compile_error)

    def test_the_request_names_the_run_by_environment(self):
        # The script runs from the requested commit's checkout; an older one ignores the environment.
        self.assertIn('RUN_ID="$run_id" python3 scripts/ci/cmux_tui_tree_request_rerun.py', self.step)
        self.assertIn("REPOSITORY", yaml.safe_load(WORKFLOW.read_text())["jobs"]["request"]["steps"][
            next(i for i, st in enumerate(yaml.safe_load(WORKFLOW.read_text())["jobs"]["request"]["steps"])
                 if st.get("id") == "request")]["env"])


if __name__ == "__main__":
    unittest.main()
