#!/usr/bin/env python3
"""scripts/ci/job_reuse.py: a job reuses only a pass that a trusted run of this repository recorded.

A pass is an Actions artifact named after the job's input key (scripts/ci/job_input_fingerprint.py).
Artifacts are listed repository-wide, so a pull request reads the passes that the base and other pull
requests recorded, which a GitHub cache entry scoped to another pull request's ref never allows. Any run
can upload an artifact, a fork pull request's included, so the lookup takes only an artifact whose run
came from this repository (head repository = repository). A lookup that fails reuses nothing.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
import multiprocessing
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/job_reuse.py"
sys.path.insert(0, str(ROOT / "scripts/ci"))

REPO_ID = 1000
FORK_ID = 2000
KEY = "job-pass-swift-test-" + "a" * 40


def artifact(run_id: int, *, name: str = KEY, head_repo: int = REPO_ID, repo: int = REPO_ID,
             expired: bool = False, created: str = "2026-10-21T10:00:00Z", sha: str = "b" * 40,
             branch: str = "topic", event: str = "pull_request") -> dict:
    return {"id": run_id * 10, "name": name, "expired": expired, "created_at": created,
            "workflow_run": {"id": run_id, "repository_id": repo, "head_repository_id": head_repo,
                             "head_branch": branch, "event": event, "head_sha": sha}}


def lookup(artifacts: list[dict] | str, key: str = KEY, *, trusted_branch: str | None = None,
           trusted_event: str | None = None, runs: list[dict] | None = None,
           trusted_workflow: str | None = None,
           **env: str) -> tuple[dict, str, int]:
    with tempfile.TemporaryDirectory() as tmp:
        listing = Path(tmp) / "artifacts.json"
        listing.write_text(artifacts if isinstance(artifacts, str) else json.dumps(
            {"total_count": len(artifacts), "artifacts": artifacts}))
        runs_path = None
        if runs is not None:
            runs_path = Path(tmp) / "runs.json"
            runs_path.write_text(json.dumps({"workflow_runs": runs}))
        environment = {"PATH": os.environ.get("PATH", ""), "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                       "GITHUB_REPOSITORY_ID": str(REPO_ID), "GITHUB_SERVER_URL": "https://github.com", **env}
        argv = [sys.executable, "-I", str(SCRIPT), "lookup", "--key", key,
                "--artifacts-json", str(listing)]
        if trusted_branch is not None:
            argv.extend(["--trusted-branch", trusted_branch])
        if trusted_event is not None:
            argv.extend(["--trusted-event", trusted_event])
        if trusted_workflow is not None:
            argv.extend(["--trusted-workflow", trusted_workflow])
        if runs_path is not None:
            argv.extend(["--runs-json", str(runs_path)])
        result = subprocess.run(argv,
                                capture_output=True, text=True, timeout=60, env=environment)
    outputs = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
    return outputs, result.stderr, result.returncode


class Lookup(unittest.TestCase):
    def test_a_pass_from_this_repository_is_reused_and_named(self):
        outputs, _, code = lookup([artifact(77, sha="c" * 40)])
        self.assertEqual(code, 0)
        self.assertEqual(outputs["hit"], "true")
        self.assertEqual(outputs["run_url"], "https://github.com/manaflow-ai/cmux/actions/runs/77")
        self.assertEqual(outputs["sha"], "c" * 40)

    def test_a_fork_pass_is_never_reused(self):
        # A fork pull request's run can upload an artifact under any name; its head repository is the fork.
        outputs, stderr, code = lookup([artifact(78, head_repo=FORK_ID)])
        self.assertEqual(code, 0)
        self.assertEqual(outputs["hit"], "false")
        outputs, _, _ = lookup([artifact(79, repo=FORK_ID, head_repo=FORK_ID)])
        self.assertEqual(outputs["hit"], "false")

    def test_a_trusted_pass_is_found_among_fork_passes(self):
        outputs, _, _ = lookup([artifact(80, head_repo=FORK_ID, created="2026-10-21T12:00:00Z"),
                                artifact(81, created="2026-10-21T09:00:00Z")])
        self.assertEqual(outputs["hit"], "true")
        self.assertTrue(outputs["run_url"].endswith("/runs/81"))

    def test_the_newest_trusted_pass_is_named(self):
        outputs, _, _ = lookup([artifact(82, created="2026-10-21T09:00:00Z"),
                                artifact(83, created="2026-10-21T11:00:00Z")])
        self.assertTrue(outputs["run_url"].endswith("/runs/83"))

    def test_an_expired_pass_or_another_key_is_not_reused(self):
        self.assertEqual(lookup([artifact(84, expired=True)])[0]["hit"], "false")
        self.assertEqual(lookup([artifact(85, name=KEY[:-1] + "b")])[0]["hit"], "false")
        self.assertEqual(lookup([])[0]["hit"], "false")

    def test_a_failed_lookup_reuses_nothing(self):
        outputs, stderr, code = lookup("not json")
        self.assertEqual((code, outputs["hit"]), (0, "false"))
        self.assertIn("::notice", stderr)
        # No repository id: nothing can be checked, so nothing is trusted.
        environment = {"GITHUB_REPOSITORY_ID": ""}
        outputs, _, code = lookup([artifact(86)], **environment)
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_legacy_lookup_rejects_incomplete_artifact_identity(self):
        item = artifact(87)
        item["workflow_run"].pop("repository_id")
        outputs, _, code = lookup([item])
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_without_a_listing_or_a_token_it_reuses_nothing(self):
        environment = {"PATH": os.environ.get("PATH", ""), "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                       "GITHUB_REPOSITORY_ID": str(REPO_ID)}
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "lookup", "--key", KEY],
                                capture_output=True, text=True, timeout=60, env=environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("hit=false", result.stdout)

    def test_a_key_that_is_not_a_pass_key_is_refused(self):
        outputs, _, code = lookup([artifact(87, name="job-pass-x")], key="job-pass-x/../y")
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_planner_lookup_accepts_only_trusted_branch_pushes(self):
        artifacts = [
            artifact(88, branch="topic", event="pull_request", created="2026-10-21T12:00:00Z"),
            artifact(89, branch="feat-cmux-next", event="pull_request", created="2026-10-21T13:00:00Z"),
            artifact(90, branch="feat-cmux-next", event="push", created="2026-10-21T11:00:00Z"),
        ]
        runs = [{"id": 90, "event": "push", "status": "completed", "conclusion": "success",
                 "head_branch": "feat-cmux-next", "repository": {"id": REPO_ID},
                 "head_repository": {"id": REPO_ID}, "path": ".github/workflows/cmux-next.yml"}]
        outputs, _, code = lookup(artifacts, trusted_branch="feat-cmux-next", trusted_event="push",
                                  trusted_workflow=".github/workflows/cmux-next.yml", runs=runs)
        self.assertEqual(code, 0)
        self.assertEqual(outputs["hit"], "true")
        self.assertTrue(outputs["run_url"].endswith("/runs/90"))

    def test_planner_lookup_misses_without_event_metadata(self):
        outputs, _, code = lookup([artifact(91, branch="feat-cmux-next", event="")],
                                  trusted_branch="feat-cmux-next", trusted_event="push")
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_planner_lookup_resolves_event_from_authoritative_run(self):
        source = artifact(92, branch="feat-cmux-next", event="")
        run = {"id": 92, "event": "push", "status": "completed", "conclusion": "success",
               "head_branch": "feat-cmux-next",
               "repository": {"id": REPO_ID}, "head_repository": {"id": REPO_ID},
               "path": ".github/workflows/cmux-next.yml"}
        outputs, _, code = lookup([source], trusted_branch="feat-cmux-next",
                                  trusted_event="push", trusted_workflow=".github/workflows/cmux-next.yml", runs=[run])
        self.assertEqual((code, outputs["hit"]), (0, "true"))

    def test_planner_lookup_rejects_authoritative_non_push(self):
        source = artifact(93, branch="feat-cmux-next", event="")
        run = {"id": 93, "event": "pull_request", "status": "completed", "conclusion": "success",
               "head_branch": "feat-cmux-next",
               "repository": {"id": REPO_ID}, "head_repository": {"id": REPO_ID},
               "path": ".github/workflows/cmux-next.yml"}
        outputs, _, code = lookup([source], trusted_branch="feat-cmux-next",
                                  trusted_event="push", trusted_workflow=".github/workflows/cmux-next.yml", runs=[run])
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_planner_lookup_rejects_a_failed_completed_run(self):
        source = artifact(95, branch="feat-cmux-next", event="")
        run = {"id": 95, "event": "push", "status": "completed", "conclusion": "failure",
               "head_branch": "feat-cmux-next", "repository": {"id": REPO_ID},
               "head_repository": {"id": REPO_ID}, "path": ".github/workflows/cmux-next.yml"}
        outputs, _, code = lookup([source], trusted_branch="feat-cmux-next",
                                  trusted_event="push", trusted_workflow=".github/workflows/cmux-next.yml", runs=[run])
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_planner_lookup_rejects_a_matching_push_from_another_workflow(self):
        source = artifact(96, branch="feat-cmux-next", event="")
        run = {"id": 96, "event": "push", "status": "completed", "conclusion": "success",
               "head_branch": "feat-cmux-next", "repository": {"id": REPO_ID},
               "head_repository": {"id": REPO_ID}, "path": ".github/workflows/other.yml"}
        outputs, _, code = lookup([source], trusted_branch="feat-cmux-next", trusted_event="push",
                                  trusted_workflow=".github/workflows/cmux-next.yml", runs=[run])
        self.assertEqual((code, outputs["hit"]), (0, "false"))

    def test_planner_lookup_can_fill_omitted_artifact_identity_from_run(self):
        source = artifact(94, branch="", event="")
        source["workflow_run"].pop("repository_id")
        source["workflow_run"].pop("head_repository_id")
        source["workflow_run"].pop("head_branch")
        run = {"id": 94, "event": "push", "status": "completed", "conclusion": "success",
               "head_branch": "feat-cmux-next",
               "repository": {"id": REPO_ID}, "head_repository": {"id": REPO_ID},
               "path": ".github/workflows/cmux-next.yml"}
        outputs, _, code = lookup([source], trusted_branch="feat-cmux-next",
                                  trusted_event="push", trusted_workflow=".github/workflows/cmux-next.yml", runs=[run])
        self.assertEqual((code, outputs["hit"]), (0, "true"))

    def test_pick_short_circuits_newest_and_parallelizes_fallback_runs(self):
        import job_reuse as jr

        def mk_run(rid: int, event: str) -> dict:
            return {"id": rid, "event": event, "status": "completed", "conclusion": "success",
                    "head_branch": "feat-cmux-next", "repository": {"id": REPO_ID},
                    "head_repository": {"id": REPO_ID}, "path": ".github/workflows/cmux-next.yml"}

        # 1. When the newest artifact is trusted, older runs are never read.
        seen_fast: list[int] = []
        items_fast = [
            artifact(101, branch="feat-cmux-next", event="", created="2026-10-21T09:00:00Z"),
            artifact(102, branch="feat-cmux-next", event="", created="2026-10-21T12:00:00Z"),
        ]
        got_fast = jr.pick(
            items_fast, KEY, str(REPO_ID), trusted_branch="feat-cmux-next", trusted_event="push",
            run_reader=lambda rid: (seen_fast.append(rid), mk_run(rid, "push"))[1],
            trusted_workflow=".github/workflows/cmux-next.yml",
        )
        self.assertEqual(got_fast["workflow_run"]["id"], 102)
        self.assertEqual(seen_fast, [102])

        # 2. When the newest artifact is untrusted, remaining distinct runs are read concurrently and memoized.
        barrier = threading.Barrier(2, timeout=5.0)
        seen_lock = threading.Lock()
        seen_fallback: list[int] = []

        def reader(rid: int) -> dict:
            with seen_lock:
                seen_fallback.append(rid)
            if rid in (202, 203):
                barrier.wait()
            return mk_run(rid, "push" if rid == 203 else "pull_request")

        items_fallback = [
            artifact(201, branch="feat-cmux-next", event="", created="2026-10-21T14:00:00Z"),
            artifact(202, branch="feat-cmux-next", event="", created="2026-10-21T13:00:00Z"),
            artifact(202, branch="feat-cmux-next", event="", created="2026-10-21T12:30:00Z"),
            artifact(203, branch="feat-cmux-next", event="", created="2026-10-21T11:00:00Z"),
        ]
        got_fb = jr.pick(
            items_fallback, KEY, str(REPO_ID), trusted_branch="feat-cmux-next", trusted_event="push",
            run_reader=reader, trusted_workflow=".github/workflows/cmux-next.yml",
        )
        self.assertEqual(got_fb["workflow_run"]["id"], 203)
        self.assertEqual(seen_fallback.count(202), 1)
        self.assertEqual(sorted(seen_fallback), [201, 202, 203])



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_JOB_REUSE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
