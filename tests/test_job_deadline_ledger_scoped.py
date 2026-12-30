#!/usr/bin/env python3
"""The gh-budget-wait ledger (a job's deadline and seconds waited) is that job's alone.

a self-hosted runner can keep $RUNNER_TEMP across jobs. On 2026-12-03 an earlier job's deadline (08:31Z) left in
$RUNNER_TEMP/gh-budget-wait/deadline was the earliest one job_deadline.end_epoch() found, so RFD 0135 gates (move)
refused to start at 09:30Z ("move_kill_drill_matrix: not started, the job ends at 08:31Z", run 47076421035) with
five hours of its own 14:29Z deadline left. The same leftover `waited` would shrink a later job's rate-limit hour.

Detector for the class: every copy that builds the ledger path (job_deadline.py ledger_dir, job_deadline.sh,
gh_budget_wait.sh, gh_app_token.sh, gh_http.py's inline fallback, publish-release-assets.py) agrees on the
per-job path, and no script under scripts/ names a bare `gh-budget-wait` directory outside them.
"""

from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))
import job_deadline  # noqa: E402

# The files allowed to build the ledger path; each is held to job_deadline.ledger_dir() below.
BUILDERS = {
    "scripts/ci/job_deadline.py", "scripts/ci/job_deadline.sh", "scripts/ci/gh_budget_wait.sh",
    "scripts/ci/gh_app_token.sh", "scripts/ci/gh_http.py", "scripts/ci/publish-release-assets.py",
}

ENVS = {
    "outside a runner": {},
    "a runner job": {"RUNNER_TRACKING_ID": "github_0b6c1f3e-0f2a-4d5e-9c1d-1a2b3c4d5e6f",
                     "GITHUB_RUN_ID": "47076421035", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "gates"},
    "no tracking id": {"GITHUB_RUN_ID": "47076421035", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_JOB": "gates"},
}


def shell_ledger_dir(script: str, env: dict[str, str]) -> str:
    """The ledger_dir a bash script computes: its ledger_job/ledger_dir assignments, run alone."""
    text = (CI / script).read_text()
    lines = [line for line in text.splitlines() if re.match(r"(ledger_job|ledger_dir)=", line)]
    assert len(lines) == 2, (script, lines)
    out = subprocess.run(["bash", "-c", "\n".join(lines) + '\nprintf %s "$ledger_dir"'], env=env,
                         capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
    return out.stdout


class LedgerScopedTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.temp = self.tmp.name

    def env(self, name: str) -> dict[str, str]:
        return {"PATH": "/usr/bin:/bin", "RUNNER_TEMP": self.temp, **ENVS[name]}

    def test_every_copy_builds_the_same_path(self) -> None:
        for name in ENVS:
            env = self.env(name)
            want = str(job_deadline.ledger_dir(env))
            with self.subTest(name):
                if ENVS[name]:
                    self.assertNotEqual(want, f"{self.temp}/gh-budget-wait")
                else:
                    self.assertEqual(want, f"{self.temp}/gh-budget-wait")
                for script in ("gh_budget_wait.sh", "gh_app_token.sh"):
                    self.assertEqual(shell_ledger_dir(script, env), want, script)
                out = subprocess.run(["bash", "-c", "source scripts/ci/job_deadline.sh; job_deadline_ledger_dir"],
                                     cwd=ROOT, env=env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
                self.assertEqual(out.stdout.strip(), want, "job_deadline.sh")
                self.assertEqual(str(self.publish_ledger(env).parent), want, "publish-release-assets.py")

    def publish_ledger(self, env: dict[str, str]) -> Path:
        saved = dict(os.environ)
        try:
            for key in ("RUNNER_TRACKING_ID", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "GITHUB_JOB"):
                os.environ.pop(key, None)
            os.environ.update(env)
            spec = importlib.util.spec_from_file_location("publish_release_assets_ledger",
                                                          CI / "publish-release-assets.py")
            module = importlib.util.module_from_spec(spec)
            # Its dataclasses look their module up in sys.modules while it loads.
            sys.modules[spec.name] = module
            spec.loader.exec_module(module)
            return module._LEDGER
        finally:
            sys.modules.pop("publish_release_assets_ledger", None)
            os.environ.clear()
            os.environ.update(saved)

    def test_an_earlier_jobs_deadline_does_not_cut_this_job(self) -> None:
        """12-03, run 47076421035: an 08:31Z deadline left in $RUNNER_TEMP by an earlier job."""
        now = int(time.time())
        stale = now - 3600
        bare = Path(self.temp) / "gh-budget-wait"
        (bare / "job-github_an-earlier-job").mkdir(parents=True)
        (bare / "deadline").write_text(str(stale))
        (bare / "job-github_an-earlier-job" / "deadline").write_text(str(stale))
        env = {**self.env("a runner job"), "JOB_END_EPOCH": str(now + 300 * 60)}
        self.assertEqual(job_deadline.end_epoch(env), now + 300 * 60)
        self.assertGreater(job_deadline.room(env=env), 0)
        out = subprocess.run(["bash", "-c", "source scripts/ci/job_deadline.sh; job_deadline_epoch"],
                             cwd=ROOT, env=env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.stdout.strip(), str(now + 300 * 60))

    def test_this_jobs_own_deadline_still_counts(self) -> None:
        env = self.env("a runner job")
        own = job_deadline.ledger_dir(env)
        own.mkdir(parents=True)
        now = int(time.time())
        (own / "deadline").write_text(str(now + 600))
        self.assertEqual(job_deadline.end_epoch({**env, "JOB_END_EPOCH": str(now + 3600)}), now + 600)

    def test_install_writes_into_this_jobs_ledger(self) -> None:
        env = {**self.env("a runner job"), "GITHUB_PATH": f"{self.temp}/github_path",
               "GITHUB_ENV": f"{self.temp}/github_env"}
        env["PATH"] = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
        fake = Path(self.temp) / "fakebin"
        fake.mkdir()
        (fake / "gh").write_text("#!/bin/sh\nexit 0\n")
        (fake / "gh").chmod(0o755)
        env["PATH"] = f"{fake}:{env['PATH']}"
        subprocess.run(["bash", str(CI / "gh_budget_wait.sh"), "--install", "--job-minutes", "10"], env=env,
                       capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        own = job_deadline.ledger_dir(env)
        self.assertTrue((own / "deadline").is_file())
        self.assertFalse((Path(self.temp) / "gh-budget-wait" / "deadline").exists())
        self.assertEqual(Path(self.temp, "github_path").read_text().strip(), str(own / "bin"))

    def test_no_other_script_builds_a_bare_ledger_path(self) -> None:
        files = subprocess.run(["git", "ls-files", "scripts", ".github"], cwd=ROOT, capture_output=True,
                               text=True, check=True).stdout.split()
        bad = []
        for f in files:
            if f in BUILDERS or "/tests/" in f or Path(f).name.startswith("test_"):
                continue
            try:
                text = (ROOT / f).read_text()
            except (UnicodeDecodeError, OSError):
                continue
            for i, line in enumerate(text.splitlines(), 1):
                if re.search(r"""gh-budget-wait["'/]""", line) and not line.lstrip().startswith("#"):
                    bad.append(f"{f}:{i}: {line.strip()}")
        self.assertEqual(bad, [], "build the ledger path with job_deadline.ledger_dir (or its shell twin), "
                                  "this job's alone, not $RUNNER_TEMP/gh-budget-wait")


def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_JOB_DEADLINE_LEDGER_SCOPED_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_classes = []
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
