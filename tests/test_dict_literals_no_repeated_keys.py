#!/usr/bin/env python3
"""No dict literal in tests/*.py repeats a string key (RFD 0212).

A hand-kept table that two PRs both extend is a merge-conflict magnet, and git's merge, or a hand resolution
that keeps both sides, can leave the same key in it twice. Python keeps the last value without a word, so an
allowance, a pin or a count silently stops meaning what its first entry says.
tests/test_ci_linux_runs_on_no_variable.py had `"helm-chart.yml": 1` twice after cmux#77565, #77506 and #79871
conflicted on its table; 24 more repeats sat in other guard tables. The cure for a table that keeps
conflicting is one file per entry (tests/runs-on-reads-variable.d); this test catches the damage either way.
"""

from __future__ import annotations

import ast
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parent


def repeated_keys(text: str) -> list[tuple[int, str, int]]:
    """(line, key, first line) for each string key a dict literal in TEXT repeats."""
    out = []
    for node in ast.walk(ast.parse(text)):
        if isinstance(node, ast.Dict):
            seen: dict[str, int] = {}
            for key in node.keys:
                if isinstance(key, ast.Constant) and isinstance(key.value, str):
                    if key.value in seen:
                        out.append((key.lineno, key.value, seen[key.value]))
                    seen.setdefault(key.value, key.lineno)
    return out


class DictLiteralsRepeatNoKey(unittest.TestCase):
    def test_no_test_table_repeats_a_key(self) -> None:
        found = []
        for path in sorted(TESTS.glob("*.py")):
            try:
                text = path.read_text(encoding="utf-8")
                found += [f"{path.name}:{line}: {key!r} (first at line {first})"
                          for line, key, first in repeated_keys(text)]
            except SyntaxError:
                continue
        self.assertEqual(found, [], "a dict literal names the same key twice and Python keeps only the last value: "
                         "keep one entry (a merge that kept both sides?)")

    def test_the_rule_sees_a_repeat(self) -> None:
        self.assertEqual(repeated_keys('X = {\n    "a.yml": 1,\n    "b.yml": 2,\n    "a.yml": 1,\n}\n'),
                         [(4, "a.yml", 2)])
        self.assertEqual(repeated_keys('X = {"a": 1, **{"a": 2}}\n'), [])


if __name__ == "__main__":
    unittest.main()
