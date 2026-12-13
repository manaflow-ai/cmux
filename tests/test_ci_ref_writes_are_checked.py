#!/usr/bin/env python3
"""A write to a git ref through the API (POST/PATCH git/refs, refs/golden/*) must have its result used.

12-06 ("HALP NIGHTLY", Leo): the golden compile ref write returned HTTP 504, the caller discarded it, the ref silently
stayed behind and the oldest unpublished landing grew to 241 minutes. Detector: in scripts Python, a bare
expression statement calling a gh/api helper on a git/refs path; in workflows and shell, a git/refs line that
swallows its failure (`|| true`, `|| :`, `|| echo`).
"""
from __future__ import annotations

import ast
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Helpers that answer True/False instead of raising; the others in scripts (gh, api, call) raise on an HTTP error.
HELPERS = {"gh_call"}
SWALLOW = re.compile(r"\|\|\s*(true|:|echo\b)")


def _mentions_refs(node: ast.AST) -> bool:
    for n in ast.walk(node):
        if isinstance(n, ast.Constant) and isinstance(n.value, str) and "git/refs" in n.value:
            return True
    return False


def discarded_python(src: str) -> list[int]:
    out = []
    for node in ast.walk(ast.parse(src)):
        if isinstance(node, ast.Expr) and isinstance(node.value, ast.Call):
            f = node.value.func
            name = f.id if isinstance(f, ast.Name) else f.attr if isinstance(f, ast.Attribute) else ""
            if name in HELPERS and _mentions_refs(node.value):
                out.append(node.lineno)
    return out


def swallowed_shell(text: str) -> list[int]:
    return [i for i, line in enumerate(text.splitlines(), 1)
            if "git/refs" in line and "gh api" in line and "DELETE" not in line and SWALLOW.search(line)]


class RefWritesCheckedTest(unittest.TestCase):
    def test_detector_catches_a_discarded_write(self):
        self.assertEqual(discarded_python('gh_call(f"repos/{r}/git/refs", "-f", "sha=1")\n'), [1])
        self.assertEqual(discarded_python('ok = gh_call(f"repos/{r}/git/refs", "-f", "sha=1")\n'), [])
        self.assertEqual(swallowed_shell('gh api "repos/$R/git/refs" -f sha=1 || true\n'), [1])
        self.assertEqual(swallowed_shell('gh api "repos/$R/git/refs" -f sha=1\n'), [])

    def test_no_ref_write_in_the_tree_discards_its_result(self):
        bad = []
        for path in sorted((ROOT / "scripts").rglob("*.py")):
            src = path.read_text(errors="replace")
            if "git/refs" in src:
                bad += [f"{path.relative_to(ROOT)}:{n}" for n in discarded_python(src)]
        for path in sorted([*(ROOT / ".github/workflows").glob("*.yml"), *(ROOT / "scripts").rglob("*.sh")]):
            bad += [f"{path.relative_to(ROOT)}:{n}" for n in swallowed_shell(path.read_text(errors="replace"))]
        self.assertEqual(bad, [], "a git/refs write whose failure is dropped: check the result, re-read the ref")


if __name__ == "__main__":
    unittest.main()
