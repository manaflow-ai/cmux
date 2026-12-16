"""The gallery advisory's mark-stale step treats a spent API quota as neutral, not a red check.

On 2026-12-15 the step's PATCH of the PR status comment hit `HTTP 403: API rate limit exceeded for installation`
(pr_status.QuotaSpent, run 49540938104). The job is continue-on-error, but its check run still read failure,
land-judge refused cmux#84305 on it, and GitHub would not rerun the run. The stale line is advisory and the next run
writes it, so a quota 403 waits for a reset inside the job's budget and retries once, or skips with a log line and
exits 0. Any other error still fails the step.

The step's inline Python runs here against fake gallery_select and pr_status modules (scripts/ci is laid from
ci-infra/stable at run time, so the step must not depend on that copy changing).
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/gallery-advisory.yml"

FAKE_PR_STATUS = textwrap.dedent('''
    import os, time
    LOG = os.environ["FAKE_LOG"]
    def _log(line):
        with open(LOG, "a") as f:
            f.write(line + "\\n")
    time.sleep = lambda s: _log(f"sleep {s:.0f}")  # the step's wait, recorded instead of slept

    class QuotaSpent(RuntimeError):
        pass

    def section(repo, pr, key):
        return "old gallery section"

    def upsert(repo, pr, key, text):
        mode = os.environ["FAKE_MODE"]
        calls = sum(1 for l in open(LOG) if l.startswith("upsert")) if os.path.exists(LOG) else 0
        _log(f"upsert {calls}")
        if mode == "other":
            raise RuntimeError("PATCH /repos/o/r/issues/comments/1: HTTP 404: Not Found")
        if mode == "far" or (mode == "near" and calls == 0) or mode == "near-twice":
            until = time.strftime("%H:%M:%SZ", time.gmtime(time.time() + float(os.environ["FAKE_RESET_IN"])))
            raise QuotaSpent(f"PATCH /repos/o/r/issues/comments/1: HTTP 403: the API quota is spent until {until}: "
                             "API rate limit exceeded for installation")
        _log("written")
        return "updated"
''')

FAKE_GALLERY_SELECT = "def stale(section, head):\n    return f'stale for {head}'\n"


def step() -> dict:
    doc = yaml.safe_load(WORKFLOW.read_text())
    return next(s for s in doc["jobs"]["mark-stale"]["steps"] if s.get("name") == "Mark the gallery section stale")


def inline_python() -> str:
    run = step()["run"]
    start = run.index("<<'PY'\n") + len("<<'PY'\n")
    return run[start:run.index("\nPY", start)]


class MarkStaleQuota(unittest.TestCase):
    def run_step(self, mode: str, reset_in: float = 3000) -> tuple[subprocess.CompletedProcess, list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            ci = Path(tmp, "scripts/ci")
            ci.mkdir(parents=True)
            (ci / "pr_status.py").write_text(FAKE_PR_STATUS)
            (ci / "gallery_select.py").write_text(FAKE_GALLERY_SELECT)
            log = Path(tmp, "log")
            env = {**os.environ, "REPOSITORY": "o/r", "PR": "84305", "HEAD_SHA": "a" * 40,
                   "MARK_STALE_WAIT_MAX_S": str(step()["env"]["MARK_STALE_WAIT_MAX_S"]),
                   "FAKE_MODE": mode, "FAKE_RESET_IN": str(reset_in), "FAKE_LOG": str(log)}
            done = subprocess.run([sys.executable, "-c", inline_python()], cwd=tmp, env=env,
                                  capture_output=True, text=True, timeout=60)
            return done, log.read_text().splitlines() if log.exists() else []

    def test_quota_spent_past_the_budget_skips_and_exits_zero(self) -> None:
        done, log = self.run_step("far", reset_in=3000)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("quota spent, skipped", done.stdout)
        self.assertNotIn("written", log)
        self.assertFalse([l for l in log if l.startswith("sleep")], log)

    def test_reset_within_the_budget_waits_retries_and_writes(self) -> None:
        done, log = self.run_step("near", reset_in=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("written", log)
        self.assertEqual([l for l in log if l.startswith("upsert")], ["upsert 0", "upsert 1"])
        self.assertTrue([l for l in log if l.startswith("sleep")], log)

    def test_still_spent_after_the_wait_skips_and_exits_zero(self) -> None:
        done, log = self.run_step("near-twice", reset_in=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("quota spent, skipped", done.stdout)
        self.assertEqual([l for l in log if l.startswith("upsert")], ["upsert 0", "upsert 1"])

    def test_any_other_http_error_still_fails(self) -> None:
        done, _ = self.run_step("other")
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("HTTP 404", done.stderr)

    def test_the_wait_fits_the_job(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text())
        job = doc["jobs"]["mark-stale"]
        self.assertTrue(job.get("continue-on-error"))
        self.assertLess(int(step()["env"]["MARK_STALE_WAIT_MAX_S"]) + 60, job["timeout-minutes"] * 60)


if __name__ == "__main__":
    unittest.main()
