#!/usr/bin/env python3
"""risk-tier.yml's merge freeze step posts its status on a second token when GitHub refuses the first.

The `merge freeze / merge freeze` commit status is a report, posted on GITHUB_TOKEN (the only token in the job
with statuses: write). cmux#55855 run 46224681913 (2026-11-29 04:31:53Z): the POST got "API rate limit exceeded
for installation" (HTTP 403) and the step ended with `##[error]Process completed with exit code 1`. The step is
continue-on-error, so the job's red came from the takeback step below it, but the error annotation was read as
the cause. A refused POST ends the step green. cmux#84508 at a3ec416c (2026-12-15): GITHUB_TOKEN's hour was spent
and the head never got the status. The step now tries the cmux-bot status token (STATUS_FALLBACK_TOKEN) next, and
only when every token is refused names the head with a `merge freeze status not posted` ::error (the step still
exits 0). A frozen pull request still posts `failure`.

Run: python3 tests/test_ci_risk_tier_freeze_status_post.py
"""

from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "risk-tier.yml"
STEP = "Check the pull request against open freezes (merge freeze status)"

FAKE_GH = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$GH_LOG"
printf 'token=%s\n' "$GH_TOKEN" >> "$GH_LOG"
if [ "$GH_MODE" = refuse ] || { [ "$GH_MODE" = refuse-first ] && [ "$GH_TOKEN" = t ]; }; then
  echo "gh: API rate limit exceeded for installation. (HTTP 403)" >&2
  exit 1
fi
"""


def freeze_step() -> dict:
    steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["evidence"]["steps"]
    return next(s for s in steps if s.get("name") == STEP)


class FreezeStatusPost(unittest.TestCase):
    def run_step(self, freeze_exit: int, gh_mode: str, fallback: str = "f") -> tuple[subprocess.CompletedProcess, str]:
        tmp = Path(tempfile.mkdtemp())
        (tmp / ".merge-freeze/scripts/ci").mkdir(parents=True)
        (tmp / ".merge-freeze/scripts/ci/merge_freeze.py").write_text(
            f"import sys\nprint('frozen: release' if {freeze_exit} == 1 else '')\nsys.exit({freeze_exit})\n")
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
        env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "GH_LOG": str(tmp / "gh.log"), "GH_MODE": gh_mode,
            "GITHUB_STEP_SUMMARY": str(tmp / "summary.md"),
            "STATUS_TOKEN": "t", "STATUS_FALLBACK_TOKEN": fallback, "REPO": "o/r", "NUMBER": "1", "BASE": "feat-cmux-next",
            "HEAD_SHA": "a" * 40, "CHANGED_FILES": "3", "RUN_URL": "https://example.invalid/run",
        }
        env.pop("BASH_ENV", None)
        done = subprocess.run(["bash", "-e", "-c", freeze_step()["run"]], cwd=tmp, env=env,
                              capture_output=True, text=True, timeout=30)
        log = (tmp / "gh.log").read_text() if (tmp / "gh.log").exists() else ""
        return done, log

    def test_refused_post_is_posted_on_the_fallback_token(self):
        # cmux#84508: GITHUB_TOKEN's hour spent; the cmux-bot status token posts it.
        done, log = self.run_step(0, "refuse-first")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("token=f", log)
        self.assertIn("state=success", log)
        self.assertNotIn("not posted", done.stdout)
        self.assertIn("::warning title=merge freeze status refused::", done.stdout)

    def test_every_token_refused_is_a_named_error_and_passes(self):
        done, log = self.run_step(0, "refuse")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("::error title=merge freeze status not posted::success was not posted", done.stdout)
        self.assertIn("rate limit exceeded", done.stdout)
        self.assertIn("token=t", log)
        self.assertIn("token=f", log)
        self.assertIn("statuses/" + "a" * 40, log)

    def test_no_fallback_token_refused_is_a_named_error(self):
        done, log = self.run_step(0, "refuse", fallback="")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("::error title=merge freeze status not posted::", done.stdout)
        self.assertEqual(log.count("token="), 1)

    def test_the_fallback_token_has_statuses_write(self):
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["evidence"]["steps"]
        mint = next(s for s in steps if s.get("id") == "freeze-status-token")
        self.assertEqual(mint["with"]["permission-statuses"], "write")
        self.assertIn("steps.freeze-status-token.outputs.token", freeze_step()["env"]["STATUS_FALLBACK_TOKEN"])

    def test_posted_status_has_no_warning(self):
        done, log = self.run_step(0, "ok")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("not posted", done.stdout)
        self.assertIn("state=success", log)

    def test_frozen_still_posts_failure(self):
        done, log = self.run_step(1, "ok")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("state=failure", log)
        self.assertIn("frozen: release", log)

    def test_the_report_post_is_not_paced(self):
        # The gh shim's job-token pacer slept 120 s before this POST (2026-12-01, job 142316003406).
        run = freeze_step()["run"]
        post = next(line for line in run.splitlines() if "statuses/$HEAD_SHA" in line)
        self.assertIn("API_CALL_LOG_PACE=off", post)


if __name__ == "__main__":
    unittest.main()
