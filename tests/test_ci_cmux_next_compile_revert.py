#!/usr/bin/env python3
"""A feat-cmux-next push whose Mac Release compile fails opens the revert of the one merge since its last pass."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import cmux_next_compile_revert as revert  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
from cmux_next_step_text import inline_steps  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next.yml"


def job(conclusion: str, step: str = "Release compile", step_conclusion: str | None = None) -> dict:
    return {"name": revert.GATE, "conclusion": conclusion,
            "steps": [{"name": "Set up job", "conclusion": "success"},
                      {"name": step, "conclusion": step_conclusion or conclusion}]}


class Verdict(unittest.TestCase):
    def test_only_a_compile_step_failure_counts(self):
        self.assertTrue(revert.compiler_failed([job("failure")]))
        self.assertTrue(revert.compiler_failed([job("skipped"), job("failure", "Record the Release compile admission")]))
        # A lost runner, a timeout or a failed setup step is not the compiler's verdict.
        self.assertFalse(revert.compiler_failed([job("failure", step_conclusion="success")]))
        self.assertFalse(revert.compiler_failed([job("timed_out")]))
        self.assertFalse(revert.compiler_failed([job("cancelled")]))
        self.assertFalse(revert.compiler_failed([]))

    def test_a_pass_of_either_gate_job_is_a_pass(self):
        self.assertEqual(revert.gate_conclusion([job("skipped"), job("success")]), "success")
        self.assertEqual(revert.gate_conclusion([job("skipped"), job("failure")]), "failure")
        self.assertEqual(revert.gate_conclusion([job("skipped")]), "")

    def test_only_a_single_merge_is_a_culprit(self):
        self.assertEqual(revert.culprit([25001]), 25001)
        self.assertIsNone(revert.culprit([]))
        self.assertIsNone(revert.culprit([25001, 25002]))


class Main(unittest.TestCase):
    def run_main(self, responses: dict, tmp: Path) -> dict[str, str]:
        def fake(path: str):
            for prefix, value in responses.items():
                if path.startswith(prefix):
                    return value
            raise AssertionError(path)

        out = tmp / "out"
        with mock.patch.object(revert, "gh_api", side_effect=fake), \
                mock.patch.object(revert, "pull_requests", return_value=responses["__prs"]):
            revert.main(["--repo", "o/r", "--run-id", "300", "--sha", "c" * 40, "--github-output", str(out)])
        values: dict[str, str] = {}
        for line in out.read_text().splitlines():
            key, _, value = line.partition("=")
            values[key] = value
        return values

    def responses(self, prs: list[int]) -> dict:
        return {
            "repos/o/r/actions/runs/300/jobs": {"jobs": [job("failure")]},
            "repos/o/r/actions/workflows/cmux-next.yml/runs": {"workflow_runs": [
                {"id": 299, "head_sha": "b" * 40}, {"id": 298, "head_sha": "a" * 40}]},
            "repos/o/r/actions/runs/299/jobs": {"jobs": [job("skipped")]},
            "repos/o/r/actions/runs/298/jobs": {"jobs": [job("success")]},
            "repos/o/r/pulls/": {"base": {"ref": "feat-cmux-next"}, "merged_at": "x", "merge_commit_sha": "d" * 40},
            "__prs": prs,
        }

    def test_one_merge_since_the_last_pass_is_named(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            values = self.run_main(self.responses([25001]), Path(tmp))
        self.assertEqual(values["pr"], "25001")
        self.assertEqual(values["merge_sha"], "d" * 40)
        self.assertEqual(values["good"], "a" * 40)

    def test_several_merges_open_nothing(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            values = self.run_main(self.responses([25001, 25002]), Path(tmp))
        self.assertEqual(values["pr"], "")


class RevertStep(unittest.TestCase):
    """The workflow's revert command on a real repository: a squash and a two-parent commit both revert."""

    def revert_script(self) -> str:
        job_ = yaml.safe_load(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["release-compile-revert"]
        run = next(step["run"] for step in job_["steps"] if step.get("name") == "Open the revert pull request")
        return run[run.index("mainline=()"):run.index("auth=")]

    def test_squash_and_two_parent_commits_revert(self):
        import subprocess
        import tempfile
        script = self.revert_script()
        for two_parents in (False, True):
            with self.subTest(two_parents=two_parents), tempfile.TemporaryDirectory() as tmp:
                def git(*args: str) -> str:
                    return subprocess.run(["git", "-C", tmp, *args], check=True, capture_output=True, text=True).stdout.strip()

                git("init", "-q", "-b", "base")
                git("config", "user.email", "t@t")
                git("config", "user.name", "t")
                Path(tmp, "a").write_text("1\n")
                git("add", "a")
                git("commit", "-qm", "base")
                git("checkout", "-qb", "topic")
                Path(tmp, "b").write_text("broken\n")
                git("add", "b")
                git("commit", "-qm", "topic")
                git("checkout", "-q", "base")
                if two_parents:
                    git("merge", "-q", "--no-ff", "-m", "two parents", "topic")
                else:
                    git("merge", "-q", "--squash", "topic")
                    git("commit", "-qm", "squash")
                sha = git("rev-parse", "HEAD")
                done = subprocess.run(["bash", "-euo", "pipefail", "-c", script], cwd=tmp,
                                      env=git_fixture_env.fixture_env({"MERGE_SHA": sha, "PR": "1", "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"}),
                                      capture_output=True, text=True)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertFalse(Path(tmp, "b").exists())


class RefusedRead(unittest.TestCase):
    def test_a_spent_rate_limit_skips_the_attribution_instead_of_failing(self):
        # The job runs only after another job failed; a spent budget made it a second red row with no
        # culprit in it (2026-11-26 01:41Z and 01:46Z). A rate-limited read now skips; other refusals raise.
        import contextlib
        import io
        import subprocess

        import cmux_next_push_attribution as attribution

        def limited(args, **kwargs):
            raise subprocess.CalledProcessError(
                1, args, output='{"message":"API rate limit exceeded for installation."}',
                stderr="gh: API rate limit exceeded for installation. (HTTP 403)")

        def missing(args, **kwargs):
            raise subprocess.CalledProcessError(1, args, output='{"message":"Not Found"}', stderr="gh: Not Found (HTTP 404)")

        argv = ["--repo", "o/r", "--run-id", "1", "--sha", "a" * 40]
        out = io.StringIO()
        with mock.patch.dict("os.environ", {"GH_READ_TOKEN": ""}), \
             mock.patch.object(attribution.subprocess, "run", side_effect=limited), \
             contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(out):
            self.assertEqual(attribution.main(argv), 0)
        self.assertIn("Attribution skipped", out.getvalue())
        with mock.patch.dict("os.environ", {"GH_READ_TOKEN": ""}), \
             mock.patch.object(attribution.subprocess, "run", side_effect=missing), \
             contextlib.redirect_stderr(io.StringIO()), \
             self.assertRaises(subprocess.CalledProcessError):
            attribution.main(argv)

    def test_a_pr_status_quota_spent_skips_the_attribution_instead_of_failing(self):
        import contextlib
        import io

        import cmux_next_push_attribution as attribution

        argv = ["--repo", "o/r", "--run-id", "1", "--sha", "a" * 40]
        out = io.StringIO()
        with mock.patch.object(attribution, "attribute",
                               side_effect=attribution.pr_status.QuotaSpent("POST issues: quota spent")), \
             mock.patch.object(attribution, "git_only_suspects") as suspects, \
             contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(out):
            self.assertEqual(attribution.main(argv), 0)
        self.assertIn("Attribution skipped", out.getvalue())
        suspects.assert_called_once_with(argv)

    def test_a_refused_read_prints_ghs_message_and_body(self):
        # gh's message (with the HTTP status) goes to stderr and the body to stdout; both are captured,
        # so the job log showed only "returned non-zero exit status 1" (2026-11-13, 05:14Z to 05:40Z).
        import contextlib
        import io
        import subprocess

        import cmux_next_push_attribution as attribution

        def run(args, **kwargs):
            raise subprocess.CalledProcessError(
                1, args, output='{"message":"API rate limit exceeded for installation ID 1."}',
                stderr="gh: API rate limit exceeded for installation ID 1. (HTTP 403)")

        err = io.StringIO()
        with mock.patch.dict("os.environ", {"GH_READ_TOKEN": ""}), \
             mock.patch.object(attribution.subprocess, "run", side_effect=run), \
             contextlib.redirect_stderr(err), \
             self.assertRaises(subprocess.CalledProcessError):
            attribution.gh_api("repos/o/r/actions/runs/1/jobs?per_page=100")
        self.assertIn("gh api repos/o/r/actions/runs/1/jobs?per_page=100 failed (exit 1)", err.getvalue())
        self.assertIn("(HTTP 403)", err.getvalue())
        self.assertIn("API rate limit exceeded for installation ID 1.", err.getvalue().split("body:", 1)[-1])


class WorkflowJob(unittest.TestCase):
    def test_the_reads_use_the_cmux_bot_read_token(self):
        # Off the repository token's hourly budget, as push attribution reads.
        steps = yaml.safe_load(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["release-compile-revert"]["steps"]
        names = [step.get("name") for step in steps]
        mint = steps[names.index("Mint the cmux-bot read token")]
        self.assertLess(names.index("Mint the cmux-bot read token"), names.index("Find the one merge to revert"))
        self.assertTrue(mint.get("continue-on-error"))
        self.assertEqual(mint["with"]["permission-actions"], "read")
        self.assertNotIn("permission-contents-write", mint["with"])
        find = steps[names.index("Find the one merge to revert")]
        self.assertEqual(find["env"]["GH_READ_TOKEN"], "${{ steps.read-token.outputs.token }}")
        self.assertEqual(find["env"]["GH_TOKEN"], "${{ github.token }}")

    def test_it_runs_after_a_failed_base_push_compile_only(self):
        job_ = yaml.safe_load(inline_steps(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["release-compile-revert"]
        self.assertEqual(job_["needs"], ["release-compile", "release-compile-fast-admission"])
        for needle in ("needs.release-compile.result == 'failure'", "needs.release-compile-fast-admission.result == 'failure'",
                       "github.event_name == 'push'", "github.ref == 'refs/heads/feat-cmux-next'"):
            self.assertIn(needle, job_["if"])
        # No write permission on the workflow token: the App token pushes and opens the revert.
        self.assertEqual(job_["permissions"], {"actions": "read", "contents": "read", "pull-requests": "read"})
        self.assertEqual(workflow_jobs.resolve(job_, "release-compile-revert").environment,
                         {"name": "ci-routing-agent", "deployment": False})
        run = "\n".join(step.get("run", "") for step in job_["steps"])
        self.assertIn("cmux_next_compile_revert.py", run)
        self.assertIn("git revert --no-edit", run)
        # A merge commit (not a squash) is reverted against its first parent.
        self.assertIn("mainline=(-m 1)", run)
        self.assertIn("base=feat-cmux-next", run)


if __name__ == "__main__":
    unittest.main()
