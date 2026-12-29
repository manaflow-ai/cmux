#!/usr/bin/env python3
"""The tree hand-off re-runs a deferred run at most twice, and never after a quota-only failure.

2026-10-27: two runs that deferred the same tree re-ran each other through
notify-unpublished-tree's hand-off until they reached attempts 15 to 17, each
re-run spending the installation's API and attestation quota that was already
blocking every tree publish.

2026-11-13: the hand-off of run 43346255778 read "API rate limit exceeded for
installation" on its first call and ended as a warning in a green job. The run
that had deferred to it was never re-run, no run built the tree, and the
nightly that waited for it gave up. A rate-limited hand-off moves to its spare
token, and one that could not run fails its job.
"""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
import io
import unittest
import unittest.mock
from datetime import datetime, timezone

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux_tui_tree_handoff.py"
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
spec = importlib.util.spec_from_file_location("handoff", SCRIPT)
handoff = importlib.util.module_from_spec(spec)
sys.modules["handoff"] = handoff
spec.loader.exec_module(handoff)
KEY = "d65ec728a5e4d6e819e95e46cdd94bb8a7fe00fb"

# A fake gh: answers from $FAKE_STATE (a JSON file) and logs every call to $FAKE_LOG, and the token of every
# call it answers to $FAKE_LOG.tokens. A token in the state's rate_limited list is refused like GitHub refuses it.
FAKE_GH = r"""#!/usr/bin/env python3
import json, os, sys
state = json.load(open(os.environ["FAKE_STATE"]))
args = sys.argv[1:]
path = next((a for a in args[1:] if a.startswith("repos/")), "")
limited_paths = state.get("rate_limited_paths", [])
if (os.environ.get("GH_TOKEN") in state.get("rate_limited", []) or
        any(fragment in path for fragment in limited_paths)):
    message = "gh: API rate limit exceeded for the repo installation (HTTP 403)"
    if state.get("rate_limit_header"):
        message += f"\nx-ratelimit-reset: {state['rate_limit_header']}"
    print(message, file=sys.stderr); sys.exit(1)
open(os.environ["FAKE_LOG"], "a").write(json.dumps(args) + "\n")
open(os.environ["FAKE_LOG"] + ".tokens", "a").write(os.environ.get("GH_TOKEN", "") + "\n")
if args[:2] == ["run", "rerun"]:
    target = args[3] if args[2] == "--job" else args[2]
    sys.exit(0 if target not in state.get("rerun_fails", []) else 1)
if "-X" in args:
    if state.get("delete_fails"):
        print(state["delete_fails"], file=sys.stderr); sys.exit(1)
    sys.exit(0)
if "/runs?" in path:
    run_ids = state.get("run_list_ids", list(state.get("runs", {}).keys()))
    runs = [dict(state["runs"][str(key)], id=int(key)) for key in run_ids if str(key) in state.get("runs", {})]
    print(json.dumps({"total_count": len(runs), "workflow_runs": runs if path.endswith("page=1") else []}))
    sys.exit(0)
if path.endswith("/logs"):
    job = path.split("/")[-2]
    if job in state.get("log_errors", []):
        sys.exit(1)
    print(state.get("logs", {}).get(job, ""))
    sys.exit(0)
if "/jobs?" in path:
    if state.get("jobs_error"):
        print("HTTP 403", file=sys.stderr); sys.exit(1)
    assert "--paginate" not in args and "per_page=100" in path, args
    # Every job fits on the first page of 100; a later page is empty. run_jobs: a deferred run's own jobs.
    run_jobs = state.get("run_jobs", {}).get(path.split("/runs/")[1].split("/")[0])
    if run_jobs is None and "jobs_pages" not in state:
        print("HTTP 404", file=sys.stderr); sys.exit(1)
    jobs = run_jobs if run_jobs is not None else [job for page in state["jobs_pages"] for job in page]
    print(json.dumps({"total_count": len(jobs), "jobs": jobs if path.endswith("page=1") else []}))
    sys.exit(0)
if "/artifacts?" in path:
    assert "--paginate" not in args and "per_page=100" in path, args
    artifacts = state.get("artifacts", [])
    print(json.dumps({"total_count": len(artifacts), "artifacts": artifacts if path.endswith("page=1") else []}))
    sys.exit(0)
run = path.rsplit("/", 1)[1]
if run not in state["runs"]:
    print("HTTP 404", file=sys.stderr); sys.exit(1)
print(json.dumps(state["runs"][run]))
"""


def job(job_id, name, conclusion, *failed_steps):
    steps = [{"name": "Set up job", "conclusion": "success"}]
    steps += [{"name": step, "conclusion": "failure"} for step in failed_steps]
    return {"id": job_id, "name": name, "conclusion": conclusion, "steps": steps}


def marker(artifact_id, run_id, branch="feat-cmux-next", expired=False):
    return {"id": artifact_id, "expired": expired, "workflow_run": {"id": run_id, "head_branch": branch}}


class QuotaOnlyFailureTests(unittest.TestCase):
    def quota(self, jobs, logs=None):
        logs = logs or {}
        return handoff.quota_only_failure(jobs, lambda j: logs.get(j["id"], ""))

    def test_attestation_steps_only(self):
        jobs = [job(1, "build", "success"),
                job(2, "publish to R2", "failure", "Attest raw binary subjects", "Attest raw binary subjects (last try)")]
        self.assertTrue(self.quota(jobs))

    def test_retry_the_attestation_step(self):
        self.assertTrue(self.quota([job(2, "publish to R2", "failure", "Retry the attestation of raw binary subjects")]))

    def test_rate_limit_in_the_log(self):
        jobs = [job(2, "publish to R2", "failure", "Upload to R2")]
        for text in ("API rate limit exceeded for installation", "You have exceeded a secondary rate limit",
                     "HTTP 429: Too Many Requests"):
            self.assertTrue(self.quota(jobs, {2: text}), text)

    def test_mixed_failure_is_not_quota(self):
        # One rate-limited job does not hide another job's real failure.
        jobs = [job(1, "build / build aarch64-apple-darwin", "failure", "cargo build"),
                job(2, "publish to R2", "failure", "Upload to R2")]
        self.assertFalse(self.quota(jobs, {2: "API rate limit exceeded"}))

    def test_other_attest_named_steps_are_not_quota(self):
        self.assertFalse(self.quota([job(2, "publish to R2", "failure", "Verify attestation bundle")]))

    def test_unreadable_log_is_not_quota(self):
        jobs = [job(2, "publish to R2", "failure", "Upload to R2")]
        self.assertFalse(handoff.quota_only_failure(jobs, lambda j: None))

    def test_no_failed_job_is_not_quota(self):
        # A cancelled daemon test leaves no failed job: the hand-off still runs (and is capped).
        self.assertFalse(self.quota([job(3, "cmux_next_ daemon tests (macOS)", "cancelled")]))

    def test_the_reporting_job_is_ignored(self):
        jobs = [job(2, "publish to R2", "failure", "Attest raw binary subjects"),
                job(9, "report an unpublished cmux-tui tree to cmux-next", "failure", "Hand the key")]
        self.assertTrue(self.quota(jobs))


# 2026-11-23 20:45Z and 11-24 17:25Z, the build legs' logs while feat-cmux-next did not compile; re-runs of the same
# tree failed on the same lines.
E0599 = ("2026-11-23T20:45:31.0255786Z error[E0599]: no method named `lock_or_recover` found for struct `ChatLocks`\n"
         "2026-11-23T20:45:31.0263638Z error: could not compile `acpmux` (lib) due to 1 previous error\n")
E0062 = ("2026-11-24T17:25:47.1285855Z error[E0062]: field `permissions` specified more than once\n"
         "2026-11-24T17:25:47.1289663Z error: could not compile `acpmux` (lib) due to 1 previous error\n")


class CompileErrorFailureTests(unittest.TestCase):
    def compile_error(self, jobs, logs):
        return handoff.compile_error_failure(jobs, lambda j: logs.get(j["id"]))

    def test_a_build_leg_that_failed_to_compile(self):
        for text in (E0599, E0062):
            jobs = [job(1, "build-linux / build x86_64-unknown-linux-musl", "failure", "Build"),
                    job(2, "build / build aarch64-apple-darwin", "failure", "Build"),
                    job(3, "cmux_next_ daemon tests", "failure", "cargo test")]
            self.assertTrue(self.compile_error(jobs, {1: text}))

    def test_one_leg_is_enough(self):
        # The darwin leg timed out, the linux leg did not compile: the tree cannot publish from this source.
        jobs = [job(1, "build-linux / build aarch64-unknown-linux-musl", "failure", "Build"),
                job(2, "build / build aarch64-apple-darwin", "failure", "Build")]
        self.assertTrue(self.compile_error(jobs, {1: E0062, 2: "The operation was canceled."}))

    def test_a_killed_or_starved_rustc_is_the_runners(self):
        for fault in ("process didn't exit successfully: `rustc` (signal: 9, SIGKILL: kill)",
                      "No space left on device (os error 28)", "memory allocation of 4096 bytes failed"):
            jobs = [job(1, "build-linux / build x86_64-unknown-linux-musl", "failure", "Build")]
            self.assertFalse(self.compile_error(jobs, {1: E0599 + fault}), fault)

    def test_a_missing_crate_is_the_runners_cache(self):
        text = "error[E0463]: can't find crate for `core`\nerror: could not compile `libc`\n"
        self.assertFalse(self.compile_error([job(1, "build / build aarch64-apple-darwin", "failure", "Build")], {1: text}))

    def test_needs_both_rustcs_code_and_cargos_verdict(self):
        jobs = [job(1, "build / build aarch64-apple-darwin", "failure", "Build")]
        self.assertFalse(self.compile_error(jobs, {1: "error[E0599]: quoted in a test name\n"}))
        self.assertFalse(self.compile_error(jobs, {1: "error: could not compile `x` due to a lint\n"}))

    def test_only_build_legs_and_readable_logs_count(self):
        # A daemon test that did not compile, or an unreadable leg log, is no evidence: the hand-off goes ahead.
        self.assertFalse(self.compile_error([job(3, "cmux_next_ daemon tests", "failure", "cargo test")], {3: E0599}))
        self.assertFalse(self.compile_error([job(1, "build / build aarch64-apple-darwin", "failure", "Build")], {}))
        self.assertFalse(self.compile_error([job(1, "build / build aarch64-apple-darwin", "success")], {1: E0599}))


FIXTURES = ROOT / "tests/fixtures/cmux_tui_tree_handoff"


class RedTreeFixtureTests(unittest.TestCase):
    """RED_TREE_MARK: base-coalesce re-opens a window after a red and the next feat-cmux-next push built the same
    tree key again. Only a compile red marks the key; a lost runner must still retry. The two logs are real jobs."""

    def verdict(self, name):
        text = (FIXTURES / name).read_text()
        return handoff.job_compile_error(job(1, "build-linux / build x86_64-unknown-linux-musl", "failure", "Build"), text)

    def test_a_compile_error_is_deterministic(self):
        # Job 140738192295: cmux-vm error[E0061] x2, "could not compile `cmux-vm`".
        self.assertTrue(self.verdict("compile-error-job-140738192295.log"))

    def test_a_runner_shutdown_is_not(self):
        # Job 140873130298: "The runner has received a shutdown signal", then "The operation was canceled".
        self.assertFalse(self.verdict("runner-shutdown-job-140873130298.log"))

    def test_a_runner_loss_after_a_compile_error_still_retries(self):
        compile_log = (FIXTURES / "compile-error-job-140738192295.log").read_text()
        for loss in ("##[error]The runner has received a shutdown signal. This can happen when the runner service is stopped",
                     "##[error]The operation was canceled.",
                     "The self-hosted runner: x lost communication with the server."):
            text = compile_log + loss + "\n"
            self.assertFalse(handoff.job_compile_error(job(1, "build / build aarch64-apple-darwin", "failure", "Build"),
                                                       text), loss)


class CandidateTests(unittest.TestCase):
    def test_order_skips_self_and_expired(self):
        artifacts = [marker(1, 10, "lane/x"), marker(2, 11), marker(3, 12), marker(4, 13, expired=True), marker(5, 99)]
        self.assertEqual([row[1] for row in handoff.order_candidates(artifacts, 99)], [12, 11, 10])

    def test_cap_two_reruns(self):
        self.assertTrue(handoff.may_rerun({"status": "completed", "run_attempt": 1})[0])
        self.assertTrue(handoff.may_rerun({"status": "completed", "run_attempt": 2})[0])
        self.assertFalse(handoff.may_rerun({"status": "completed", "run_attempt": 3})[0])
        self.assertFalse(handoff.may_rerun({"status": "completed", "run_attempt": 17})[0])

    def test_live_run_is_not_rerun(self):
        self.assertFalse(handoff.may_rerun({"status": "in_progress", "run_attempt": 1})[0])


_WORKFLOW_DOC: dict | None = None


def _workflow() -> dict:
    global _WORKFLOW_DOC
    if _WORKFLOW_DOC is None:
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        _WORKFLOW_DOC = yaml.load(WORKFLOW.read_text(), Loader=loader)
    return _WORKFLOW_DOC


def _fake_gh_run(cmd, state, calls, tokens):
    args = list(cmd[1:])
    path = next((a for a in args[1:] if a.startswith("repos/")), "")
    limited_paths = state.get("rate_limited_paths", [])
    if (os.environ.get("GH_TOKEN") in state.get("rate_limited", []) or
            any(fragment in path for fragment in limited_paths)):
        message = "gh: API rate limit exceeded for the repo installation (HTTP 403)"
        if state.get("rate_limit_header"):
            message += f"\nx-ratelimit-reset: {state['rate_limit_header']}"
        return subprocess.CompletedProcess(cmd, 1, "", message + "\n")
    calls.append(args)
    tokens.append(os.environ.get("GH_TOKEN", ""))
    if args[:2] == ["run", "rerun"]:
        target = args[3] if args[2] == "--job" else args[2]
        rc = 0 if target not in state.get("rerun_fails", []) else 1
        return subprocess.CompletedProcess(cmd, rc, "", "")
    if "-X" in args:
        if state.get("delete_fails"):
            return subprocess.CompletedProcess(cmd, 1, "", str(state["delete_fails"]) + "\n")
        return subprocess.CompletedProcess(cmd, 0, "", "")
    if "/runs?" in path:
        run_ids = state.get("run_list_ids", list(state.get("runs", {}).keys()))
        runs = [dict(state["runs"][str(key)], id=int(key)) for key in run_ids if str(key) in state.get("runs", {})]
        out = json.dumps({"total_count": len(runs), "workflow_runs": runs if path.endswith("page=1") else []})
        return subprocess.CompletedProcess(cmd, 0, out + "\n", "")
    if path.endswith("/logs"):
        job_id = path.split("/")[-2]
        if job_id in state.get("log_errors", []):
            return subprocess.CompletedProcess(cmd, 1, "", "")
        return subprocess.CompletedProcess(cmd, 0, state.get("logs", {}).get(job_id, "") + "\n", "")
    if "/jobs?" in path:
        if state.get("jobs_error"):
            return subprocess.CompletedProcess(cmd, 1, "", "HTTP 403\n")
        assert "--paginate" not in args and "per_page=100" in path, args
        run_jobs = state.get("run_jobs", {}).get(path.split("/runs/")[1].split("/")[0])
        if run_jobs is None and "jobs_pages" not in state:
            return subprocess.CompletedProcess(cmd, 1, "", "HTTP 404\n")
        jobs = run_jobs if run_jobs is not None else [j for page in state["jobs_pages"] for j in page]
        out = json.dumps({"total_count": len(jobs), "jobs": jobs if path.endswith("page=1") else []})
        return subprocess.CompletedProcess(cmd, 0, out + "\n", "")
    if "/artifacts?" in path:
        assert "--paginate" not in args and "per_page=100" in path, args
        artifacts = state.get("artifacts", [])
        out = json.dumps({"total_count": len(artifacts), "artifacts": artifacts if path.endswith("page=1") else []})
        return subprocess.CompletedProcess(cmd, 0, out + "\n", "")
    run = path.rsplit("/", 1)[1]
    if run not in state["runs"]:
        return subprocess.CompletedProcess(cmd, 1, "", "HTTP 404\n")
    return subprocess.CompletedProcess(cmd, 0, json.dumps(state["runs"][run]) + "\n", "")


class CommandTests(unittest.TestCase):
    """Runs the script's CLI in-process against a fake gh dispatcher."""

    def run_handoff(self, state, token="t", spare="", extra=(), fault_result="failure"):
        calls: list[list[str]] = []
        tokens: list[str] = []
        with tempfile.TemporaryDirectory() as tmp:
            output_path = Path(tmp, "output")
            env_updates = {
                "GH_TOKEN": token,
                "GH_TOKEN_SPARE": spare,
                "CMUX_TUI_HANDOFF_WAIT_MAX_S": "0",
                "GITHUB_OUTPUT": str(output_path),
            }
            stdout_buf, stderr_buf = io.StringIO(), io.StringIO()
            argv = ["--repo", "o/r", "--run-id", "99", "--key", KEY, "--fault-result", fault_result, *extra]
            with unittest.mock.patch.dict(os.environ, env_updates, clear=False), \
                    unittest.mock.patch.object(handoff, "HANDOFF_WAIT_MAX_S", 0), \
                    unittest.mock.patch.object(handoff.subprocess, "run",
                                               lambda cmd, **_kw: _fake_gh_run(cmd, state, calls, tokens)), \
                    unittest.mock.patch("sys.stdout", stdout_buf), \
                    unittest.mock.patch("sys.stderr", stderr_buf):
                if not token:
                    os.environ.pop("GH_TOKEN", None)
                try:
                    rc = handoff.main(argv)
                except SystemExit as exc:
                    rc = exc.code if isinstance(exc.code, int) else 1
            self.tokens = tokens
            self.outputs = (dict(line.split("=", 1) for line in output_path.read_text().splitlines())
                            if output_path.exists() else {})
            result = subprocess.CompletedProcess(argv, rc, stdout_buf.getvalue(), stderr_buf.getvalue())
            return result, calls

    def test_reruns_the_newest_feat_run_under_the_cap_and_deletes_its_marker(self):
        state = {"jobs_pages": [[job(1, "build", "failure", "cargo build")], [job(3, "publish to R2", "skipped")]],
                 "artifacts": [marker(31, 12), marker(32, 13), marker(33, 10, "lane/x")],
                 "runs": {"13": {"status": "completed", "run_attempt": 3},
                          "12": {"status": "completed", "run_attempt": 2}}}
        result, calls = self.run_handoff(state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Not re-running run 13", result.stdout)
        self.assertIn("Re-ran run 12", result.stdout)
        self.assertIn(["run", "rerun", "12", "--repo", "o/r"], calls)
        self.assertIn(["api", "-X", "DELETE", "repos/o/r/actions/artifacts/31"], calls)
        self.assertFalse(any(c[:3] == ["run", "rerun", "13"] for c in calls))
        lists = [c for c in calls if c[0] == "api" and c[-1].endswith("per_page=100&page=1")]
        self.assertEqual(len(lists), 2, "jobs and artifacts are each one bounded page")
        self.assertFalse(any("--paginate" in c for c in calls))

    def test_a_superseded_feat_run_is_not_rerun(self):
        # Latest wins: a newer feat-cmux-next push at another commit builds its own tree, so an older deferred
        # run is not rebuilt whole. Same-commit newest, other branches and an unreadable newest are re-run as before.
        feat = {"status": "completed", "run_attempt": 1, "head_branch": "feat-cmux-next", "head_sha": "a" * 40}
        newer = {"status": "in_progress", "run_attempt": 1, "head_branch": "feat-cmux-next", "head_sha": "b" * 40}
        base = {"jobs_pages": [[job(1, "build", "failure", "cargo build")]], "artifacts": [marker(31, 12)]}
        result, calls = self.run_handoff({**base, "runs": {"12": feat, "20": newer}, "run_list_ids": ["20"]})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("superseded by run 20", result.stdout)
        self.assertFalse(any(c[:2] == ["run", "rerun"] for c in calls))
        for state in ({**base, "runs": {"12": feat, "20": dict(newer, head_sha="a" * 40)}, "run_list_ids": ["20"]},
                      {**base, "runs": {"12": feat, "20": newer}, "run_list_ids": []},
                      {**base, "runs": {"12": dict(feat, head_branch="main"), "20": newer}, "run_list_ids": ["20"],
                       "artifacts": [marker(31, 12, "main")]}):
            with self.subTest(state=state["runs"]["12"]["head_branch"]):
                result, calls = self.run_handoff(state)
                self.assertIn(["run", "rerun", "12", "--repo", "o/r"], calls, result.stdout + result.stderr)

    def test_superseded(self):
        run = {"id": 12, "head_branch": "feat-cmux-next", "head_sha": "a"}
        self.assertTrue(handoff.superseded(run, {"id": 20, "head_sha": "b"}))
        self.assertFalse(handoff.superseded(run, {"id": 20, "head_sha": "a"}))
        self.assertFalse(handoff.superseded(run, {"id": 10, "head_sha": "b"}))
        self.assertFalse(handoff.superseded(run, None))
        self.assertFalse(handoff.superseded(dict(run, head_branch="main"), {"id": 20, "head_sha": "b"}))

    def test_quota_only_owner_hands_nothing_off(self):
        state = {"jobs_pages": [[job(2, "publish to R2", "failure", "Upload to R2")]],
                 "logs": {"2": "Error: Failed to persist attestation: API rate limit exceeded for installation."},
                 "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, calls = self.run_handoff(state)
        self.assertEqual(result.returncode, 0)
        self.assertIn("tree hand-off skipped", result.stdout)
        self.assertFalse(any(c[:2] == ["run", "rerun"] for c in calls))

    def test_success_result_skips_without_api_calls(self):
        result, calls = self.run_handoff({}, fault_result="success")
        self.assertEqual(result.returncode, 0)
        self.assertIn("no tree hand-off", result.stdout)
        self.assertEqual(calls, [])

    def test_unknown_fault_result_fails_closed_without_api_calls(self):
        for fault_result in ("", "secret-shaped-${{ github.token }}", "bogus"):
            with self.subTest(fault_result=fault_result):
                result, calls = self.run_handoff({}, fault_result=fault_result)
                self.assertEqual(result.returncode, 2)
                self.assertIn("invalid publish-tree result", result.stderr)
                if fault_result:
                    self.assertNotIn(fault_result, result.stderr)
                self.assertEqual(calls, [])

    def test_an_owner_that_did_not_compile_hands_nothing_off(self):
        state = {"jobs_pages": [[job(1, "build-linux / build x86_64-unknown-linux-musl", "failure", "Build"),
                                 job(2, "build / build aarch64-apple-darwin", "failure", "Build")]],
                 "logs": {"1": E0599, "2": E0599},
                 "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, calls = self.run_handoff(state)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Rust compile error", result.stdout)
        self.assertFalse(any(c[:2] == ["run", "rerun"] for c in calls))
        # RED_TREE_MARK: the workflow marks the key, and a later push of the same key skips its builds.
        self.assertEqual(self.outputs.get("red_tree"), "true")
        # Each log is read once though both checks read it.
        self.assertEqual(sum(1 for c in calls if c[-1].endswith("/jobs/1/logs")), 1)

    # 2026-11-13: f8a39fdd's run 43425734678 deferred tree 77865e8e to its owner at attempt 3, built nothing,
    # and the owner published only its own commit's manifest: f8a39fdd answered 404. A published tree
    # re-runs every run that deferred to it (not one), past the build hand-off's cap, so each writes its
    # own commit manifest; a live run keeps its marker.
    def test_published_reruns_every_deferred_run_and_keeps_a_live_ones_marker(self):
        state = {"artifacts": [marker(31, 12), marker(32, 13), marker(33, 10, "lane/x"), marker(34, 14)],
                 "runs": {"13": {"status": "completed", "run_attempt": 3},
                          "12": {"status": "completed", "run_attempt": 1},
                          "10": {"status": "completed", "run_attempt": 2},
                          "14": {"status": "in_progress", "run_attempt": 1}}}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        reruns = [c[2] for c in calls if c[:2] == ["run", "rerun"]]
        self.assertEqual(sorted(reruns), ["10", "12", "13"])
        deletes = [c[-1] for c in calls if "-X" in c]
        self.assertEqual(sorted(deletes), [f"repos/o/r/actions/artifacts/{a}" for a in (31, 32, 33)])
        self.assertIn("Not re-running run 14", result.stdout)
        run_lists = [c for c in calls if c[0] == "api" and "/actions/workflows/cmux-tui-artifacts.yml/runs?" in " ".join(c)]
        self.assertEqual(len(run_lists), 1, "all deferred run records come from one bounded list")
        # The published hand-off does not read the owner's jobs: it re-runs whether or not the owner failed.
        self.assertFalse(any("/runs/99/jobs?" in c[-1] for c in calls if c[0] == "api"))

    # 2026-11-21: 827 manifest re-runs on 11-20 re-ran whole runs (about 7 jobs each, 5,286 runner-min) to
    # write one manifest. A deferred run whose adopt job ran re-runs that job alone; one whose adopt job
    # never ran (skipped) is re-run whole.
    def test_published_reruns_only_the_adopt_job_when_it_ran(self):
        adopt = handoff.ADOPT_JOB_NAME
        state = {"artifacts": [marker(31, 12), marker(32, 13), marker(33, 14)],
                 "runs": {"12": {"status": "completed", "run_attempt": 1},
                          "13": {"status": "completed", "run_attempt": 1},
                          "14": {"status": "completed", "run_attempt": 1}},
                 "run_jobs": {"12": [job(501, "cmux-tui tree preflight", "success"), job(502, adopt, "success")],
                              "13": [job(601, adopt, "skipped")],
                              "14": [job(701, adopt, "failure")]}}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        reruns = sorted(c[2:-2] for c in calls if c[:2] == ["run", "rerun"])
        self.assertEqual(reruns, [["--job", "502"], ["--job", "701"], ["13"]])
        self.assertIn("job 502", result.stdout)
        self.assertIn("the whole run", result.stdout)

    def test_published_job_rerun_failure_fails_the_step(self):
        state = {"artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}},
                 "run_jobs": {"12": [job(502, handoff.ADOPT_JOB_NAME, "success")]}, "rerun_fails": ["502"]}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 1)
        self.assertIn(["run", "rerun", "--job", "502", "--repo", "o/r"], calls)
        self.assertFalse(any(c[:3] == ["run", "rerun", "12"] for c in calls))

    def test_published_page_miss_reads_candidate_by_id_without_repository_paging(self):
        other_ids = list(range(1000, 1100))
        runs = {str(run_id): {"status": "completed", "run_attempt": 1} for run_id in other_ids}
        runs["12"] = {"status": "completed", "run_attempt": 1}
        state = {"artifacts": [marker(31, 12)], "runs": runs, "run_list_ids": other_ids}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Re-ran run 12", result.stdout)
        self.assertEqual(sum(1 for call in calls if "/actions/workflows/cmux-tui-artifacts.yml/runs?" in " ".join(call)), 1)
        self.assertIn(["api", "repos/o/r/actions/runs/12"], calls)
        self.assertEqual(sum(1 for call in calls if "/actions/runs?" in " ".join(call)), 0)

    def test_published_rerun_failure_fails_the_step(self):
        state = {"artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}},
                 "rerun_fails": ["12"]}
        result, _ = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=deferred runs not re-run::", result.stdout)

    def test_published_with_no_markers_makes_one_artifact_read(self):
        result, calls = self.run_handoff({"artifacts": []}, extra=("--published",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("No run of tree", result.stdout)
        self.assertEqual([call for call in calls if call[0] == "api"],
                         [["api", "repos/o/r/actions/artifacts?name=cmux-tui-tree-deferred-"
                           + KEY + "&per_page=100&page=1"]])

    def test_published_cap_is_a_backstop(self):
        self.assertTrue(handoff.may_rerun({"status": "completed", "run_attempt": 3}, handoff.PUBLISHED_MAX_ATTEMPT)[0])
        self.assertFalse(handoff.may_rerun({"status": "completed", "run_attempt": 5}, handoff.PUBLISHED_MAX_ATTEMPT)[0])

    def test_published_reruns_and_page_miss_fetches_run_in_parallel(self):
        miss_barrier = threading.Barrier(3, timeout=5.0)
        rerun_barrier = threading.Barrier(3, timeout=5.0)
        state = {
            "artifacts": [marker(31, 12), marker(32, 13), marker(33, 14)],
            "runs": {
                "12": {"status": "completed", "run_attempt": 1},
                "13": {"status": "completed", "run_attempt": 1},
                "14": {"status": "completed", "run_attempt": 1},
            },
            "run_list_ids": [],
        }
        calls: list[list[str]] = []
        tokens: list[str] = []
        lock = threading.Lock()

        def gated_run(cmd, **_kw):
            args = list(cmd[1:])
            path = next((a for a in args[1:] if a.startswith("repos/")), "")
            if args[:1] == ["api"] and path in (
                "repos/o/r/actions/runs/12",
                "repos/o/r/actions/runs/13",
                "repos/o/r/actions/runs/14",
            ):
                miss_barrier.wait()
            elif args[:2] == ["run", "rerun"]:
                rerun_barrier.wait()
            with lock:
                return _fake_gh_run(cmd, state, calls, tokens)

        stdout_buf = io.StringIO()
        with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t", "CMUX_TUI_HANDOFF_WAIT_MAX_S": "0"}, clear=False), \
                unittest.mock.patch.object(handoff, "HANDOFF_WAIT_MAX_S", 0), \
                unittest.mock.patch.object(handoff.subprocess, "run", side_effect=gated_run), \
                unittest.mock.patch("sys.stdout", stdout_buf):
            rc = handoff.main(["--repo", "o/r", "--run-id", "99", "--key", KEY, "--published"])
        self.assertEqual(rc, 0, stdout_buf.getvalue())
        lines = [line for line in stdout_buf.getvalue().splitlines() if line.startswith("Re-ran run ")]
        # Deterministic candidates order: newest run first (14, 13, 12).
        self.assertEqual([line.split()[2] for line in lines], ["14", "13", "12"])

    def test_every_candidate_capped_warns(self):
        state = {"jobs_pages": [[job(1, "build", "failure", "cargo build")]],
                 "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 17}}}
        result, _ = self.run_handoff(state)
        self.assertIn("::warning::no run that deferred tree", result.stdout)

    def test_api_failure_is_an_error_that_fails_the_step(self):
        result, _ = self.run_handoff({"jobs_error": True, "jobs_pages": []})
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"::error title=tree not handed off::tree {KEY} was not handed off", result.stdout)
        self.assertIn("cmux-tui-tree-request.yml", result.stdout)

    # The owner of 2026-11-13: a failed build, a feat-cmux-next run that deferred to it.
    DEFERRED = {"jobs_pages": [[job(1, "build / build aarch64-apple-darwin", "cancelled")]],
                "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}}}

    def test_rate_limited_token_moves_to_the_spare_token_and_hands_the_key_on(self):
        result, calls = self.run_handoff({**self.DEFERRED, "rate_limited": ["t"]}, spare="s")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::notice title=tree hand-off token::", result.stdout)
        self.assertIn("Re-ran run 12", result.stdout)
        self.assertIn(["run", "rerun", "12", "--repo", "o/r"], calls)
        self.assertIn(["api", "-X", "DELETE", "repos/o/r/actions/artifacts/31"], calls)
        self.assertEqual(set(self.tokens), {"s"}, "every answered call used the spare token")
        self.assertEqual(result.stdout.count("hand-off token"), 1, "the hand-off moves to the spare token once")

    def test_spare_token_is_unused_while_the_first_token_answers(self):
        result, _ = self.run_handoff(self.DEFERRED, spare="s")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Re-ran run 12", result.stdout)
        self.assertEqual(set(self.tokens), {"t"})

    def test_rate_limit_without_a_spare_token_fails_the_step_and_reruns_nothing(self):
        for spare, limited in (("", ["t"]), ("t", ["t"]), ("s", ["t", "s"])):
            with self.subTest(spare=spare, limited=limited):
                result, calls = self.run_handoff({**self.DEFERRED, "rate_limited": limited}, spare=spare)
                self.assertEqual(result.returncode, 1)
                self.assertIn(f"::error title=tree not handed off::tree {KEY} was not handed off", result.stdout)
                self.assertIn("no attempt before ", result.stdout)
                self.assertIn("repo installation's API limit", result.stdout)
                self.assertFalse(any(c[:2] == ["run", "rerun"] for c in calls),
                                 "no call was answered, so nothing was re-run")

    def test_published_rate_limit_is_a_quota_only_error_with_retry_boundary(self):
        state = {"rate_limited": ["t"], "artifacts": [marker(31, 12)],
                 "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=deferred runs not re-run::[quota-only]", result.stdout)
        self.assertIn("run 99; no attempt before ", result.stdout)
        self.assertIn("the repo installation's API limit", result.stdout)
        self.assertNotIn("installation ID", result.stdout)
        self.assertFalse(any(c[:2] == ["run", "rerun"] for c in calls))

    def test_published_candidate_metadata_rate_limit_names_the_deferred_run(self):
        state = {"rate_limited_paths": ["/actions/workflows/cmux-tui-artifacts.yml/runs?"],
                 "artifacts": [marker(31, 12)],
                 "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 1)
        self.assertIn("[quota-only]", result.stdout)
        self.assertIn("published tree; run 12; no attempt before ", result.stdout)
        self.assertNotIn("published tree; run 99;", result.stdout)
        self.assertFalse(any(c[:2] == ["run", "rerun"] for c in calls))

    def test_rate_limit_reset_header_wins_over_full_hour_fallback(self):
        now = datetime(2026, 11, 17, 4, 55, 31, tzinfo=timezone.utc)
        self.assertEqual(handoff.quota_retry_before("x-ratelimit-reset: 1794891631", now), "05:01Z")
        self.assertEqual(handoff.quota_retry_before("API rate limit exceeded", now), "05:56Z")

    def test_refused_call_reset_wins_over_a_different_rate_limit_answer(self):
        state = {"rate_limited": ["t"], "rate_limit_reset": "1794891600", "rate_limit_header": "1794891631",
                 "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, calls = self.run_handoff(state, extra=("--published",))
        self.assertEqual(result.returncode, 1)
        self.assertIn("no attempt before 05:01Z", result.stdout)
        self.assertFalse(any(c[:3] == ["api", "rate_limit", "--jq"] for c in calls))

    def test_other_refusals_do_not_spend_the_spare_token(self):
        # HTTP 403 without a rate limit (the fake's jobs_error) is not a quota refusal.
        result, _ = self.run_handoff({"jobs_error": True, "jobs_pages": []}, spare="s")
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("hand-off token", result.stdout)
        self.assertEqual(set(self.tokens), {"t"})

    def test_delete_failure_warns_and_passes_the_step_since_the_key_was_handed_on(self):
        state = {"jobs_pages": [[job(1, "build", "failure", "cargo build")]], "delete_fails": "HTTP 502",
                 "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, _ = self.run_handoff(state)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Re-ran run 12", result.stdout)
        self.assertIn("::warning::could not delete deferred marker 31", result.stdout)
        self.assertNotIn("::error", result.stdout)

    def test_a_marker_the_rerun_already_took_away_is_no_warning(self):
        # Run 43364473890 (2026-11-13): it re-ran its deferred run, and the marker's delete answered 404.
        state = {"jobs_pages": [[job(1, "build", "failure", "cargo build")]], "delete_fails": "gh: Not Found (HTTP 404)",
                 "artifacts": [marker(31, 12)], "runs": {"12": {"status": "completed", "run_attempt": 1}}}
        result, calls = self.run_handoff(state)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(["run", "rerun", "12", "--repo", "o/r"], calls)
        self.assertIn("Deferred marker 31 of run 12 was already gone.", result.stdout)
        self.assertNotIn("::warning", result.stdout)

    def test_unreadable_log_run_and_rerun_failures_warn(self):
        state = {"jobs_pages": [[job(2, "publish to R2", "failure", "Upload to R2")]], "log_errors": ["2"],
                 "rerun_fails": ["13"],
                 "artifacts": [marker(31, 14), marker(32, 13), marker(33, 12)],
                 "runs": {"13": {"status": "completed", "run_attempt": 1},
                          "12": {"status": "completed", "run_attempt": 1}}}
        result, _ = self.run_handoff(state)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("::warning::could not read the log of job 2", result.stdout)
        self.assertIn("::warning::could not read run 14", result.stdout)
        self.assertIn("::warning::could not re-run run 13", result.stdout)
        self.assertIn("Re-ran run 12", result.stdout)

    def test_missing_token_warns(self):
        result, _ = self.run_handoff({"jobs_pages": []}, token="")
        self.assertEqual(result.returncode, 2)
        self.assertIn("::warning::", result.stderr)



class SameFailureTests(unittest.TestCase):
    """SAME_FAILURE_SKIP: only a platform failure (5xx, rate limit, lost runner) is worth a re-run."""

    RUN = {"id": 48692109182, "run_attempt": 4, "conclusion": "failure"}
    PREFLIGHT = {"id": 1, "name": "cmux-tui tree preflight", "conclusion": "failure"}

    def check(self, run, jobs, logs):
        return handoff.same_failure(run, lambda _run_id: jobs, lambda job: logs.get(job["id"]))

    def test_a_preflight_refusal_is_not_rerun(self):
        why = self.check(self.RUN, [self.PREFLIGHT],
                         {1: "::error title=arm64-only commit manifest::... was already published without x86_64"})
        self.assertIn("same commit fails the same way", why)
        self.assertIn("cmux-tui tree preflight", why)

    def test_a_5xx_or_rate_limit_or_lost_runner_is_rerun(self):
        for text in ("gh api repos/o/r/git/refs got a GitHub server error on all 4 tries",
                     "gh: API rate limit exceeded for installation", "HTTP 502",
                     "The self-hosted runner lost communication with the server."):
            self.assertIsNone(self.check(self.RUN, [self.PREFLIGHT], {1: text}), text)

    def test_an_unreadable_log_counts_as_the_commits_own(self):
        self.assertIsNotNone(self.check(self.RUN, [self.PREFLIGHT], {}))

    def test_a_run_that_did_not_fail_and_a_startup_failure_are_rerun(self):
        self.assertIsNone(self.check({**self.RUN, "conclusion": "success"}, [self.PREFLIGHT], {}))
        self.assertIsNone(self.check({**self.RUN, "conclusion": "startup_failure"}, [], {}))


class WorkflowTests(unittest.TestCase):
    def test_hand_off_step_runs_the_capped_script(self):
        workflow = _workflow()
        notify = workflow["jobs"]["notify-unpublished-tree"]
        step = next(s for s in notify["steps"] if s.get("name") == "Hand the key to a run that deferred to this one")
        self.assertIn("scripts/ci/cmux_tui_tree_handoff.py", step["run"])
        self.assertIn('--fault-result "$FAULT_RESULT"', step["run"])
        self.assertEqual(step["env"]["FAULT_RESULT"], "${{ needs.publish-tree.result }}")
        self.assertEqual(notify["permissions"].get("actions"), "write")
        checkout = next(s for s in notify["steps"] if "actions/checkout" in str(s.get("uses", "")))
        self.assertIn("scripts/ci", checkout["with"]["sparse-checkout"])
        # No step of the workflow re-runs a run around the cap.
        self.assertNotIn("gh run rerun", WORKFLOW.read_text())

    def test_a_hand_off_that_could_not_run_fails_the_job_and_has_a_spare_token(self):
        workflow = _workflow()
        notify = workflow["jobs"]["notify-unpublished-tree"]
        steps = notify["steps"]
        step = next(s for s in steps if s.get("name") == "Hand the key to a run that deferred to this one")
        self.assertNotIn("continue-on-error", step, "a hand-off that could not run is the job's red, not a warning")
        # The CI pool App's token first, the workflow token without it (#51604); the bot App's token, or the
        # workflow token behind a pool token, is the spare.
        self.assertEqual(step["env"]["GH_TOKEN"], "${{ env.CI_POOL_GH_TOKEN || github.token }}")
        self.assertEqual(step["env"]["GH_TOKEN_SPARE"],
                         "${{ steps.cmux-bot-token.outputs.token || env.CI_POOL_GH_TOKEN && github.token || '' }}")
        mint = next(s for s in steps if s.get("id") == "cmux-bot-token")
        self.assertLess(steps.index(mint), steps.index(step))
        self.assertEqual(mint["uses"], "actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1")
        # A mint that fails leaves the hand-off on the workflow token.
        self.assertTrue(mint["continue-on-error"])
        self.assertIn("vars.CMUX_BOT_APP_ID != ''", mint["if"])
        # Only the trunk runs the nightly reads (pushes and dispatches) get the App's token; a branch push keeps
        # the workflow token.
        self.assertIn("(github.event_name == 'push' || github.event_name == 'workflow_dispatch') && "
                      "(github.ref == 'refs/heads/feat-cmux-next' || github.ref == 'refs/heads/main')", mint["if"])
        self.assertEqual(mint["with"], {"client-id": "${{ vars.CMUX_BOT_CLIENT_ID }}",
                                        "private-key": "${{ secrets.CMUX_BOT_APP_KEY }}",
                                        "permission-actions": "write"})
        self.assertEqual(workflow_jobs.resolve(notify, "notify-unpublished-tree").environment,
                         {"name": "ci-routing-agent", "deployment": False})

    def test_a_dispatch_owner_hands_off(self):
        # 2026-11-25: owner 45636236995, a feat-cmux-next dispatch, failed its musl leg; the push-only hand-off
        # was skipped, and nightly-next run 45640205782, which had deferred to it, stayed green and unbuilt.
        workflow = _workflow()
        notify = workflow["jobs"]["notify-unpublished-tree"]
        step = next(s for s in notify["steps"] if s.get("name") == "Hand the key to a run that deferred to this one")
        self.assertIn("github.event_name == 'workflow_dispatch'", step["if"])
        self.assertIn("github.event_name == 'push'", step["if"])
        # The job still admits a dispatch only on the trunks, whose runs hold the claim.
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", notify["if"])

    def test_a_compile_red_tree_key_skips_the_next_push_builds(self):
        workflow = _workflow()
        jobs = workflow["jobs"]
        pre = jobs["tree-preflight"]
        lookup = next(s for s in pre["steps"] if s.get("id") == "red-tree")
        self.assertIn("actions/cache/restore@", lookup["uses"])
        self.assertTrue(lookup["with"]["lookup-only"])
        self.assertEqual(lookup["with"]["key"], "cmux-tui-red-tree-${{ steps.inspect.outputs.key }}")
        # Only a first attempt of a feat-cmux-next push skips; a re-run always builds; the var turns it off.
        for part in ("github.run_attempt == 1", "refs/heads/feat-cmux-next", "github.event_name == 'push'",
                     "format('{0}', vars.NEXT_TUI_RED_TREE_SKIP) != '0'"):
            self.assertIn(part, lookup["if"])
        self.assertEqual(pre["outputs"]["red_known"], "${{ steps.red-tree.outputs.cache-hit }}")
        for name in ("build-linux", "build", "build-windows", "cmux-next-daemon-tests"):
            self.assertIn("needs.tree-preflight.outputs.red_known != 'true'", jobs[name]["if"], name)
        notify = jobs["notify-unpublished-tree"]
        save = next(s for s in notify["steps"] if s.get("name") == "Save the compile-red marker")
        self.assertIn("actions/cache/save@", save["uses"])
        self.assertEqual(save["with"]["key"], "cmux-tui-red-tree-${{ needs.tree-preflight.outputs.key }}")
        self.assertEqual(save["with"]["path"], lookup["with"]["path"])
        self.assertIn("steps.handoff.outputs.red_tree == 'true'", save["if"])
        hand = next(s for s in notify["steps"] if s.get("id") == "handoff")
        self.assertIn("needs.tree-preflight.outputs.red_known != 'true'", hand["if"])


class QuotaWaitTests(unittest.TestCase):
    """QUOTA_WAIT_RETRY (cmux#51086): run 45060021944's hand-off was refused with "no attempt before 21:27Z" and
    nothing retried it. A refusal that resets within HANDOFF_WAIT_MAX_S is waited out in the job, once."""

    NOW = datetime(2026, 11, 22, 21, 20, 0, tzinfo=timezone.utc)

    def run_main(self, outcomes, extra=()):
        calls, slept = [], []

        def fake(*_args):
            calls.append(1)
            outcome = outcomes[len(calls) - 1]
            if outcome is not None:
                raise handoff.QuotaRefused(outcome)
        target = "rerun_published" if "--published" in extra else "handoff"
        with unittest.mock.patch.object(handoff, target, fake), \
                unittest.mock.patch.object(handoff, "HANDOFF_WAIT_MAX_S", 20 * 60), \
                unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t"}), \
                unittest.mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            # Base requires --fault-result for a hand-off (validate_fault_result); a failed publish-tree hands off.
            fault = () if "--published" in extra else ("--fault-result", "failure")
            code = handoff.main(["--repo", "o/r", "--run-id", "99", "--key", KEY, *fault, *extra],
                                sleep=slept.append, now=lambda: self.NOW)
        return code, len(calls), slept, out.getvalue()

    def test_a_reset_within_the_bound_is_waited_out_and_retried_once(self):
        for extra in ((), ("--published",)):
            with self.subTest(extra=extra):
                code, calls, slept, out = self.run_main(["21:27Z", None], extra)
                self.assertEqual(code, 0, out)
                self.assertEqual(calls, 2)
                self.assertEqual(slept, [7 * 60 + handoff.HANDOFF_WAIT_SLACK_S])
                self.assertIn("waits for the API limit", out)

    def test_a_second_refusal_after_the_wait_is_the_error(self):
        code, calls, slept, out = self.run_main(["21:27Z", "21:40Z"])
        self.assertEqual(code, 1)
        self.assertEqual(calls, 2)
        self.assertEqual(len(slept), 1)
        self.assertIn("::error title=tree not handed off::", out)

    def test_a_reset_past_the_bound_errors_at_once(self):
        for extra in ((), ("--published",)):
            with self.subTest(extra=extra):
                code, calls, slept, out = self.run_main(["22:20Z"], extra)
                self.assertEqual(code, 1)
                self.assertEqual((calls, slept), (1, []))
                self.assertIn("no attempt before 22:20Z", out)

    def test_wait_seconds(self):
        with unittest.mock.patch.object(handoff, "HANDOFF_WAIT_MAX_S", 20 * 60):
            slack = handoff.HANDOFF_WAIT_SLACK_S
            self.assertEqual(handoff.quota_wait_seconds("21:27Z", self.NOW), 7 * 60 + slack)
            self.assertIsNone(handoff.quota_wait_seconds("21:41Z", self.NOW))
            self.assertIsNone(handoff.quota_wait_seconds("bogus", self.NOW))
            # A minute just past (the reset already landed) retries at once, not tomorrow.
            self.assertEqual(handoff.quota_wait_seconds("21:20Z", self.NOW.replace(second=30)), slack)
            late = datetime(2026, 11, 22, 23, 55, tzinfo=timezone.utc)
            self.assertEqual(handoff.quota_wait_seconds("00:05Z", late), 10 * 60 + slack)

    def test_hand_off_jobs_leave_room_for_the_wait(self):
        jobs = _workflow()["jobs"]
        for name in ("notify-unpublished-tree", "rerun-deferred-commits"):
            self.assertGreaterEqual(jobs[name]["timeout-minutes"] * 60, 20 * 60 + 5 * 60, name)


class DownloadStallRetryTests(unittest.TestCase):
    """DOWNLOAD_STALL_RETRY (cmux#51086): run 45060021944's "Download the Linux arm64 cmux-tui" hung until the
    30-minute job limit cancelled the publish. Each required download has a stall bound and one gated retry."""

    REQUIRED = {"publish-tree": ("Download the macOS arm64 cmux-tui", "Download the Linux x86_64 cmux-tui",
                                 "Download the Linux arm64 cmux-tui"),
                "publish": ("Download cmux-tui binaries", "Download cmux-relay binaries",
                            "Download chatmux-relay binaries")}

    def test_required_downloads_have_a_stall_bound_and_a_gated_retry(self):
        jobs = _workflow()["jobs"]
        for job, names in self.REQUIRED.items():
            steps = {step.get("name"): step for step in jobs[job]["steps"]}
            budget = 0
            for name in names:
                with self.subTest(job=job, step=name):
                    first, retry = steps[name], steps.get(f"{name} (try 2)")
                    self.assertTrue(first["uses"].startswith("actions/download-artifact@"))
                    self.assertIsInstance(first.get("timeout-minutes"), int)
                    self.assertIs(first.get("continue-on-error"), True)
                    self.assertIsNotNone(retry, "no try 2")
                    # The Unix RC reuse pass has already verified these binaries.
                    # Keep both attempts on the same eligibility condition, and
                    # require the explicit reuse guard wherever the workflow
                    # declares the RC build-mode output.
                    eligibility = (
                        "env.CMUX_TUI_PUBLISH_PASS != 'unix' || "
                        "needs.tree-preflight.outputs.rc_build_mode != 'reuse-universal'"
                        if job == "publish" and "rc_build_mode" in
                        jobs.get("tree-preflight", {}).get("outputs", {})
                        else None
                    )
                    # A Linux download is skipped for the darwin-only variant (RFD 0275): its retry gates the same way.
                    darwin_only = ("needs.tree-preflight.outputs.variant != 'darwin-only'"
                                   if job == "publish-tree" and "Linux" in name else None)
                    self.assertEqual(first.get("if"), eligibility or darwin_only)
                    failure = f"steps.{first['id']}.outcome == 'failure'"
                    if eligibility:
                        expected_retry = f"({eligibility}) && {failure}"
                    elif darwin_only:
                        expected_retry = f"{darwin_only} && {failure}"
                    else:
                        expected_retry = failure
                    self.assertEqual(retry["if"], expected_retry)
                    self.assertEqual(retry["uses"], first["uses"])
                    self.assertEqual(retry["with"], first["with"])
                    self.assertIsInstance(retry.get("timeout-minutes"), int)
                    self.assertNotIn("continue-on-error", retry, "a second stall fails the job")
                    budget += first["timeout-minutes"] + retry["timeout-minutes"]
            self.assertLess(budget, jobs[job]["timeout-minutes"], f"{job}: the job limit must outlast its retries")
        tree_steps = {step.get("name"): step for step in jobs["publish-tree"]["steps"]}
        for name in ("Download the macOS x86_64 cmux-tui", "Download the Windows x86_64 cmux-tui"):
            self.assertIsInstance(tree_steps[name].get("timeout-minutes"), int, name)



class RateLimitNotReset(unittest.TestCase):
    RUN = {"id": 1, "conclusion": "failure", "run_attempt": 1}
    JOB = {"id": 2, "name": "write the commit manifest from the published tree", "conclusion": "failure",
           "completed_at": "2026-12-11T06:53:17Z"}
    LOG = "Error: Failed to persist attestation: API rate limit exceeded for installation."

    def check(self, now, log=LOG):
        return handoff.same_failure(self.RUN, lambda _id: [self.JOB], lambda _job: log, now=lambda: now)

    def test_a_rate_limit_inside_its_hour_is_not_rerun(self):
        self.assertIn("RATE_LIMIT_NOT_RESET", self.check(handoff._epoch("2026-12-11T07:05:00Z")))

    def test_a_rate_limit_past_its_hour_is_rerun(self):
        self.assertIsNone(self.check(handoff._epoch("2026-12-11T08:00:00Z")))

    def test_a_5xx_is_rerun_at_once(self):
        self.assertIsNone(self.check(handoff._epoch("2026-12-11T06:54:00Z"), "HTTP 502 from the API"))


class JobLogOnOldGh(unittest.TestCase):
    def test_an_old_gh_without_the_escape_flag_still_reads_the_log(self):
        calls = []

        def fake(*args, **_kw):
            calls.append(args)
            if "--allow-escape-sequences" in args:
                return subprocess.CompletedProcess(args, 1, "", "unknown flag: --allow-escape-sequences")
            return subprocess.CompletedProcess(args, 0, "the log", "")
        original = handoff._gh
        handoff._gh = fake
        try:
            self.assertEqual(handoff._job_log("o/r", 7).stdout, "the log")
        finally:
            handoff._gh = original
        self.assertEqual(len(calls), 2)


class SameSignatureTwice(unittest.TestCase):
    JOB = {"id": 2, "name": "publish to R2", "conclusion": "failure", "completed_at": "2026-12-11T10:24:55Z"}
    LOG1 = "2026-12-11T10:00:01.1Z ##[error]cmux-tui/4700b711d863: another run wrote it first within 480s"
    LOG2 = "2026-12-11T10:24:55.9Z ##[error]cmux-tui/4700b711d863: another run wrote it first within 480s"

    def check(self, prior_log, attempt=2):
        run = {"id": 1, "conclusion": "failure", "run_attempt": attempt}
        logs = {2: self.LOG2, 3: prior_log}
        prior = lambda _run, _attempt: [{**self.JOB, "id": 3}]
        return handoff.same_failure(run, lambda _id: [self.JOB], lambda job: logs[job["id"]], prior_jobs=prior)

    def test_the_same_errors_in_two_attempts_are_not_rerun_whatever_the_class(self):
        self.assertIn("SAME_SIGNATURE_TWICE", self.check(self.LOG1))
        rate = "##[error]API rate limit exceeded for installation"
        run = {"id": 1, "conclusion": "failure", "run_attempt": 2}
        self.assertIn("SAME_SIGNATURE_TWICE", handoff.same_failure(
            run, lambda _id: [self.JOB], lambda _job: rate, prior_jobs=lambda _r, _a: [{**self.JOB, "id": 3}]))

    def test_a_different_error_in_the_earlier_attempt_falls_through(self):
        self.assertNotIn("SAME_SIGNATURE_TWICE", self.check("##[error]HTTP 502 Bad Gateway") or "")

if __name__ == "__main__":
    unittest.main()
