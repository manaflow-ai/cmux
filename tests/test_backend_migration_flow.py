#!/usr/bin/env python3
"""Behavior of scripts/check-backend-migration-flow.py in a scratch Git repository."""
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "check-backend-migration-flow.py"


def sh(cwd, *args):
    subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True)


class BackendMigrationFlowTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.remote, self.repo = root / "remote.git", root / "work"
        git_fixture_env.init_repo(self.remote, "--bare", "-b", "feat-cmux-next", cwd=root)
        sh(root, "git", "init", "-q", "-b", "feat-cmux-next", str(self.repo))
        for k, v in (("user.email", "t@example.com"), ("user.name", "t"), ("commit.gpgsign", "false")):
            sh(self.repo, "git", "config", k, v)
        (self.repo / "backend/db/migrations").mkdir(parents=True)
        (self.repo / "backend/db/migrations/0001_init.sql").write_text("CREATE TABLE t (id text);\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-qm", "init")
        sh(self.repo, "git", "remote", "add", "origin", str(self.remote))
        sh(self.repo, "git", "push", "-q", "origin", "feat-cmux-next")

    def tearDown(self):
        self.tmp.cleanup()

    def run_check(self, **env):
        clean = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS", "CMUX_BACKEND_MIGRATION_PR")}
        # No gh credentials: open_pr_base() finds no PR, as for a direct push.
        clean.update(GH_TOKEN="invalid", GH_CONFIG_DIR=self.tmp.name, **env)
        return subprocess.run([sys.executable, str(SCRIPT)], cwd=self.repo, env=clean, capture_output=True, text=True)

    def test_no_migration_change_passes(self):
        (self.repo / "README.md").write_text("x\n")
        self.assertEqual(self.run_check().returncode, 0)

    def test_new_migration_without_pr_fails(self):
        (self.repo / "backend/db/migrations/0002_add.sql").write_text("-- phase: expand\nALTER TABLE t ADD COLUMN n text;\n")
        sh(self.repo, "git", "add", "-A")
        sh(self.repo, "git", "commit", "-qm", "add")
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("without an open PR", result.stderr)

    def test_override_for_a_pr_branch_passes(self):
        (self.repo / "backend/db/migrations/0002_add.sql").write_text("-- phase: expand\nALTER TABLE t ADD COLUMN n text;\n")
        self.assertEqual(self.run_check(CMUX_BACKEND_MIGRATION_PR="1").returncode, 0)

    def test_edit_to_shared_migration_fails_even_with_override(self):
        with (self.repo / "backend/db/migrations/0001_init.sql").open("a") as f:
            f.write("-- edited\n")
        result = self.run_check(CMUX_BACKEND_MIGRATION_PR="1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("append-only", result.stderr)

    def test_ci_skips(self):
        (self.repo / "backend/db/migrations/0002_add.sql").write_text("x")
        self.assertEqual(self.run_check(CI="true").returncode, 0)


class ContractAfterDeployTests(unittest.TestCase):
    def test_contract_files_wait_longer_than_old_code_may_run(self):
        """Durable Objects may run the version before a deploy for 5 minutes after it."""
        waits = {}
        for f in sorted((SCRIPT.parent.parent / ".github/workflows").glob("*.yml")):
            for call in re.findall(r"^ *(bun migrate-mysql\.ts .*--phase all.*)$", f.read_text(), re.M):
                wait = re.search(r"--settle-seconds (\d+)", call)
                waits[f.name] = int(wait.group(1)) if wait else 0
        self.assertLessEqual({"backend.yml", "mobile-worker-dev-deploy.yml"}, set(waits))
        self.assertEqual({}, {name: s for name, s in waits.items() if s <= 300})


if __name__ == "__main__":
    unittest.main()
