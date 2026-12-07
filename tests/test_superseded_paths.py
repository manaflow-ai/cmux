#!/usr/bin/env python3
"""Tests of scripts/ci/superseded_paths.py: the registry loads and its replacements exist, and a change
that adds code inside or a call into a superseded path fails unless it names the entry.

    python3 tests/test_superseded_paths.py
"""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): no git maintenance
# left writing into a scratch repository when it is removed.
_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(git_fixture_env)
CHECKER = ROOT / "scripts/ci/superseded_paths.py"
REGISTRY = ROOT / "docs/superseded.toml"

MOVE_SWIFT = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudMove.swift"
AGENT_CLI = "cmux-tui/crates/cmux-tui/src/link/agent_cli.rs"
NEW_PATHS = [
    "cmux-tui/crates/acpmux/src/auto_session/runtime/moves.rs",
    "cmux-tui/crates/acpmux/src/auto_session/runtime/give.rs",
    "cmux-tui/crates/acpmux/src/auto_session/runtime/projection.rs",
    "cmux-tui/crates/cmux-tui/src/link/sync_cli/project.rs",
    "cmux-tui/crates/cmux-cloud-start-core/src/spare_setup.rs",
    "cmux-tui/crates/cmux-tui/src/link/sync_cli/estimate.rs",
]


def run(cwd: Path, *args: str, env: dict | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(args, cwd=cwd, capture_output=True, text=True, env=env)


class Repo:
    """A scratch git repository holding the real registry and stand-ins for the paths it names."""

    def __init__(self, tmp: Path):
        self.root = tmp
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
        env = git_fixture_env.fixture_env()
        self.git = lambda *a: subprocess.run([*git, *a], cwd=tmp, check=True, capture_output=True, text=True, env=env)
        git_fixture_env.init_repo(tmp, "-b", "base")
        (tmp / "docs").mkdir()
        (tmp / "docs/superseded.toml").write_text(REGISTRY.read_text(encoding="utf-8"), encoding="utf-8")
        for path in [MOVE_SWIFT, AGENT_CLI, *NEW_PATHS]:
            self.write(path, "// stand-in\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "base")

    def write(self, path: str, text: str) -> None:
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def append(self, path: str, text: str) -> None:
        file = self.root / path
        self.write(path, (file.read_text(encoding="utf-8") if file.exists() else "") + text)

    def commit(self, message: str = "change") -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def check(self, body: str = "") -> subprocess.CompletedProcess:
        env = {k: v for k, v in git_fixture_env.fixture_env().items() if k != "BODY"}
        if body:
            env["BODY"] = body
        return run(self.root, sys.executable, "-I", str(CHECKER), "--base", "HEAD~1", "--head", "HEAD", env=env)


class SupersededPaths(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self._tmp.name))

    def tearDown(self):
        self._tmp.cleanup()

    def test_the_real_registry_is_valid_and_its_replacements_exist(self):
        result = run(ROOT, sys.executable, "-I", str(CHECKER), "--validate")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_new_call_into_the_old_move_fails_and_names_the_replacement(self):
        self.repo.append(MOVE_SWIFT, "        _ = await cli.startChatPreflight(local: folder.root)\n")
        self.repo.commit()
        result = self.repo.check()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("move-to-cloud-folder-scan", result.stdout)
        self.assertIn("cmux-tui/crates/cmux-tui/src/link/sync_cli/project.rs", result.stdout)
        self.assertIn(f"{MOVE_SWIFT}:2: new call into", result.stdout)

    def test_new_code_inside_an_old_path_fails(self):
        self.repo.append(AGENT_CLI, "fn faster_pump() {}\n")
        self.repo.commit()
        result = self.repo.check()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("move-to-cloud-agent-transfer", result.stdout)
        self.assertIn("new code inside", result.stdout)
        self.assertIn("auto_session/runtime/moves.rs", result.stdout)

    def test_naming_the_entry_passes_beside_the_code_in_a_commit_or_in_the_body(self):
        self.repo.append(AGENT_CLI, "fn fix() {} // superseded-ok: move-to-cloud-agent-transfer fix while #1 lands\n")
        self.repo.commit()
        self.assertEqual(self.repo.check().returncode, 0)
        self.repo.append(AGENT_CLI, "fn fix2() {}\n")
        self.repo.commit()
        self.assertEqual(self.repo.check().returncode, 1)
        result = self.repo.check(body="superseded-ok: move-to-cloud-agent-transfer the last fix before removal")
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_another_entrys_name_does_not_pass(self):
        self.repo.append(AGENT_CLI, "fn fix() {} // superseded-ok: move-to-cloud-folder-scan\n")
        self.repo.commit()
        self.assertEqual(self.repo.check().returncode, 1)

    def test_deleting_old_code_comments_and_tests_pass(self):
        self.repo.write(AGENT_CLI, "")
        self.repo.append("cmux-tui/crates/cmux-tui/src/other.rs", "// was `cli.agentMove(` before the runtime\n")
        self.repo.append("cmux-tui/crates/cmux-tui/src/link/agent_cli/tests.rs", "fn pins_old() {}\n")
        self.repo.append("Packages/macOS/CmuxNext/Tests/MoveTests.swift", "_ = try await cli.agentMove(from: a)\n")
        self.repo.commit()
        result = self.repo.check()
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_the_new_runtime_and_unrelated_code_pass(self):
        self.repo.append("cmux-tui/crates/acpmux/src/auto_session/runtime/moves.rs", "fn move_chat() {}\n")
        self.repo.append("cmux-tui/crates/cmux-tui/src/other.rs", "fn agent_move_count() {}\n")
        self.repo.commit()
        self.assertEqual(self.repo.check().returncode, 0)

    def test_a_landed_one_parent_commit_is_not_judged_again(self):
        self.repo.append(AGENT_CLI, "fn faster_pump() {}\n")
        self.repo.commit()
        result = run(self.repo.root, sys.executable, "-I", str(CHECKER))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("not a pull request merge commit", result.stdout)

    def test_a_pull_request_merge_commit_is_judged_by_default(self):
        self.repo.git("checkout", "-q", "-b", "pr")
        self.repo.append(AGENT_CLI, "fn faster_pump() {}\n")
        self.repo.commit("pr change")
        self.repo.git("checkout", "-q", "base")
        self.repo.append("README.md", "base moved\n")
        self.repo.commit("base moved")
        self.repo.git("merge", "-q", "--no-ff", "-m", "merge", "pr")
        result = run(self.repo.root, sys.executable, "-I", str(CHECKER))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("move-to-cloud-agent-transfer", result.stdout)

    def test_a_registry_entry_with_no_replacement_is_refused(self):
        self.repo.write("docs/superseded.toml", '[[entry]]\nid = "x"\nsince = "2026-12-04"\nold = "o"\nnew = "n"\nwhy = "w"\npaths = ["a"]\n')
        self.repo.commit()
        result = self.repo.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("lacks new_paths", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=1)
