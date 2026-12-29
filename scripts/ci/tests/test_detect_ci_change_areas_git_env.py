#!/usr/bin/env python3
"""The router's git calls ignore a caller's GIT_DIR/GIT_INDEX_FILE/GIT_WORK_TREE.

2026-12-10: a commit hook's relative GIT_INDEX_FILE=.git/index leaked into an agent's shell from a
test fixture's commit. In a worktree, .git is a file, so the router's `git sparse-checkout set`
failed ("index file open failed: Not a directory"), _tree_is_complete() read False, and every
helper walk answered "could not search".
"""
import ast
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path: one module object per file (the script module load check).
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402

LEAKED = {"GIT_INDEX_FILE": ".git/index", "GIT_DIR": ".git", "GIT_WORK_TREE": "/nonexistent", "GIT_PREFIX": ""}


def git(cwd, *args):
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid", GIT_COMMITTER_NAME="t",
               GIT_COMMITTER_EMAIL="t@example.invalid", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, env=env)


_GIT_ENV_ON = False
_GIT_ENV = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def setUpModule():
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV.start()


def tearDownModule():
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV.stop()


class RouterGitEnvTests(unittest.TestCase):
    def test_sparse_worktree_widens_with_a_leaked_relative_index(self):
        with tempfile.TemporaryDirectory() as scratch:
            main = pathlib.Path(scratch) / "main"
            main.mkdir()
            git(main, "init", "-q", "-b", "main")
            (main / ".github").mkdir()
            (main / ".github" / "checkout-lean.json").write_text('{"sparse_checkout": ["/*"]}\n')
            (main / "a.txt").write_text("a\n")
            git(main, "add", "-A")
            git(main, "commit", "-q", "-m", "init")
            tree = pathlib.Path(scratch) / "tree"
            git(main, "worktree", "add", "-q", str(tree), "HEAD")
            git(tree, "sparse-checkout", "set", "--no-cone", "/.github/")
            self.assertTrue((tree / ".git").is_file())
            self.assertFalse((tree / "a.txt").exists())
            module._tree_is_complete.cache_clear()
            with mock.patch.dict(os.environ, LEAKED):
                self.assertTrue(module._tree_is_complete(str(tree)))
            self.assertTrue((tree / "a.txt").exists())

    def test_every_router_subprocess_drops_git_location_variables(self):
        source = pathlib.Path(module.__file__).read_text(encoding="utf-8")
        calls = [node for node in ast.walk(ast.parse(source)) if isinstance(node, ast.Call)
                 and isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name)
                 and node.func.value.id == "subprocess"
                 and node.func.attr in {"run", "check_output", "Popen", "call", "check_call"}]
        self.assertTrue(calls)
        for call in calls:
            env = next((kw.value for kw in call.keywords if kw.arg == "env"), None)
            self.assertTrue(isinstance(env, ast.Call) and getattr(env.func, "id", "") == "_git_env",
                            f"line {call.lineno}: pass env=_git_env()")
        with mock.patch.dict(os.environ, LEAKED):
            self.assertFalse(set(module._git_env()) & module.GIT_LOCATION_VARIABLES)


if __name__ == "__main__":
    unittest.main()
