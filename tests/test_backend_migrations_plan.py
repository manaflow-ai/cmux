"""backend-migrations.yml plan: a PR that does not touch backend/db/migrations
passes without the GitHub API. The installation's API quota ran out under load
and failed the plan on cmux-next UI PRs (#17602, #17609) that change no SQL."""

from __future__ import annotations

import sys
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/backend-migrations.yml"


def step_script() -> str:
    doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    step = next(s for s in doc["jobs"]["plan"]["steps"] if s.get("name") == "Changed files and head migrations")
    return step["run"]


def git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@e"}
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True, env=env).stdout.strip()


class PlanWithoutTheApi(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        src = self.tmp / "src"
        src.mkdir()
        git(src, "init", "-q", "-b", "feat-cmux-next")
        git(src, "config", "uploadpack.allowAnySHA1InWant", "true")
        (src / "backend/db/migrations").mkdir(parents=True)
        (src / "backend/db/migrations/0001_init.sql").write_text("create table t (id int);\n")
        (src / "webviews").mkdir()
        (src / "webviews/App.tsx").write_text("base\n")
        git(src, "add", "-A")
        git(src, "commit", "-qm", "base")
        self.base = git(src, "rev-parse", "HEAD")
        git(src, "checkout", "-q", "-b", "pr")
        self.src = src
        # A gh that answers like the exhausted installation quota.
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text("#!/bin/sh\necho 'gh: API rate limit exceeded for installation. (HTTP 403)' >&2\nexit 1\n")
        (bin_dir / "gh").chmod(0o755)
        self.path = f"{bin_dir}:{os.environ['PATH']}"

    def run_plan(self, head: str) -> tuple[int, str, str]:
        work = self.tmp / "work"
        if work.exists():
            subprocess.run(["rm", "-rf", str(work)], check=True)
        work.mkdir()
        subprocess.run(["git", "clone", "-q", "--depth=1", f"file://{self.src}", str(work / "trusted"), "--branch", "feat-cmux-next"], check=True)
        output = self.tmp / "output"
        output.write_text("")
        env = {**os.environ, "PATH": self.path, "GH_TOKEN": "t", "EVENT": "pull_request_target", "PR": "1",
               "BASE_SHA": self.base, "HEAD_SHA": head, "REPO": "o/r", "BASE_REF": "feat-cmux-next",
               "GITHUB_OUTPUT": str(output)}
        result = subprocess.run(["bash", "-e", "-c", step_script()], cwd=work, env=env, capture_output=True, text=True)
        return result.returncode, output.read_text(), result.stdout + result.stderr

    def test_a_pr_without_migration_changes_needs_no_api(self):
        (self.src / "webviews/App.tsx").write_text("ui change\n")
        git(self.src, "commit", "-qam", "ui")
        code, output, log = self.run_plan(git(self.src, "rev-parse", "HEAD"))
        self.assertEqual(code, 0, log)
        self.assertIn("migrations=false", output)

    def test_a_pr_that_adds_a_migration_still_lists_its_files(self):
        (self.src / "backend/db/migrations/0002_more.sql").write_text("create table u (id int);\n")
        git(self.src, "add", "-A")
        git(self.src, "commit", "-qm", "migration")
        code, output, log = self.run_plan(git(self.src, "rev-parse", "HEAD"))
        # The listing goes through the API, which this gh refuses: the plan fails
        # closed rather than pass a migration it could not inspect.
        self.assertNotEqual(code, 0, log)
        self.assertNotIn("migrations=false", output)


class GateSkipsWithoutMigrationChanges(unittest.TestCase):
    """A succeeded plan with no migration change starts no gate VM: the skipped job keeps its name and
    reads as success for the required check. A failed plan or a migration change still runs it."""

    def test_the_gate_skips_only_on_a_clean_plan(self):
        gate = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["gate"]
        self.assertIn("!(needs.plan.result == 'success' && needs.plan.outputs.migrations != 'true')", gate["if"])
        self.assertIn("always()", gate["if"])


# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = _git_fixture_importlib.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = _git_fixture_importlib.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
cancel_superseded = _script_module.load(
    _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "test_ci_pr_runs_cancel_superseded.py"))


class OnlyReadOnlyRunsCancel(unittest.TestCase):
    """A newer head cancels a run that only reads; the run an apply label starts is never cancelled
    (it could stop between applying a migration and recording it), and an unrelated label takes no runner."""

    def setUp(self):
        self.workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))

    def run_of(self, action: str, label: str | None = None, run: int = 1) -> dict:
        context = cancel_superseded.pr_context(self.workflow, "pull_request_target", 101, run)
        context["github"]["event"]["action"] = action
        if label is not None:
            context["github"]["event"]["label"] = {"name": label}
        concurrency = self.workflow["concurrency"]
        jobs = self.workflow["jobs"]
        return {
            "group": cancel_superseded._text(cancel_superseded.resolve(concurrency["group"], context)),
            "cancels": cancel_superseded._truthy(cancel_superseded.resolve(concurrency["cancel-in-progress"], context)),
            "plan": cancel_superseded.condition(jobs["plan"]["if"], context),
            "gate_name": cancel_superseded._text(cancel_superseded.resolve(jobs["gate"]["name"], context)),
        }

    def test_pushes_cancel_and_the_apply_label_never_does(self):
        push, apply = self.run_of("synchronize"), self.run_of("labeled", "backend:apply-migrations")
        self.assertTrue(push["cancels"])
        self.assertFalse(apply["cancels"])
        self.assertNotEqual(push["group"], apply["group"])
        self.assertTrue(apply["plan"])
        self.assertEqual(apply["gate_name"], "backend migrations applied")

    def test_full_ci_still_runs_with_the_pushes(self):
        full = self.run_of("labeled", "full-ci")
        self.assertTrue(full["plan"])
        self.assertEqual(full["group"], self.run_of("synchronize")["group"])

    def test_an_unrelated_label_takes_no_runner_and_replaces_nothing(self):
        for label in ("area: docs", "harness:claude", "fix-cause:flake"):
            run = self.run_of("labeled", label)
            self.assertFalse(run["plan"], label)
            self.assertNotEqual(run["group"], self.run_of("synchronize")["group"], label)
            self.assertNotEqual(run["gate_name"], "backend migrations applied", label)


if __name__ == "__main__":
    unittest.main()
