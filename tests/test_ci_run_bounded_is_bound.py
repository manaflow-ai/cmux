#!/usr/bin/env python3
"""Every scripts/ci function that calls run_bounded has it bound, and pr_red_checks_comment reads a PR head.

cmux-infra 1c0d845ce3 moved scripts/ci's subprocess calls onto ci_process_tree.run_bounded. In
pr_red_checks_comment.py, git_head got the call but not the import (changed_files imports it locally), so every
pull request's `pr-red-checks / comment` job died with `NameError: name 'run_bounded' is not defined` (cmux run
48946479433, PR #80954). git_head's `except` names OSError and SubprocessError, so the NameError escaped, and the
land judge then refused the PR for a red it could not compare with feat-cmux-next. A name a function calls must be
imported at module level, in that function, or defined there.
"""
import ast
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts" / "ci"


def module_binds(tree, name):
    for node in tree.body:
        if isinstance(node, (ast.Import, ast.ImportFrom)) and any((a.asname or a.name) == name for a in node.names):
            return True
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == name:
            return True
        if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == name for t in node.targets):
            return True
        if isinstance(node, ast.Try) and module_binds(ast.Module(body=node.body + [h for x in node.handlers for h in x.body], type_ignores=[]), name):
            return True
        if isinstance(node, ast.If) and module_binds(ast.Module(body=node.body + node.orelse, type_ignores=[]), name):
            return True
    return False


def function_binds(func, name):
    for node in ast.walk(func):
        if isinstance(node, (ast.Import, ast.ImportFrom)) and any((a.asname or a.name) == name for a in node.names):
            return True
        if isinstance(node, ast.Name) and node.id == name and isinstance(node.ctx, ast.Store):
            return True
        if isinstance(node, ast.arg) and node.arg == name:
            return True
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == name:
            return True
    return False


def unbound_calls(name="run_bounded"):
    found = []
    for path in sorted(SCRIPTS.rglob("*.py")):
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        if name not in text and text.isascii():
            continue
        try:
            tree = ast.parse(text)
        except SyntaxError:
            continue
        if module_binds(tree, name):
            continue
        for func in ast.walk(tree):
            if not isinstance(func, (ast.FunctionDef, ast.AsyncFunctionDef)):
                continue
            calls = any(isinstance(n, ast.Name) and n.id == name and isinstance(n.ctx, ast.Load) for n in ast.walk(func))
            if calls and not function_binds(func, name):
                found.append(f"{path.relative_to(ROOT)}:{func.lineno} {func.name}")
    return found


class RunBoundedIsBound(unittest.TestCase):
    def test_no_function_calls_run_bounded_unbound(self):
        self.assertEqual(unbound_calls(), [], "import run_bounded (from ci_process_tree) where it is called")

    def test_git_head_reads_the_ls_remote_sha(self):
        sys.path.insert(0, str(SCRIPTS))
        import pr_red_checks_comment as mod
        self.assertIs(mod, sys.modules["pr_red_checks_comment"])
        self.assertEqual(Path(mod.__file__).resolve(), (SCRIPTS / "pr_red_checks_comment.py").resolve())
        sha = "a" * 40
        done = subprocess.CompletedProcess([], 0, stdout=f"{sha}\trefs/pull/1/head\n", stderr="")
        import ci_process_tree
        with mock.patch.object(ci_process_tree, "run_bounded", return_value=done), \
                mock.patch.object(subprocess, "run", return_value=done):
            self.assertEqual(mod.git_head(1, remote="origin"), sha)


if __name__ == "__main__":
    unittest.main()
