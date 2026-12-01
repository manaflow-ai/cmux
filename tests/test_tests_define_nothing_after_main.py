#!/usr/bin/env python3
"""No test file defines a test after its `if __name__ == "__main__":` block.

CI runs these files with plain `python3 FILE`, so the main block runs at the
point Python reaches it: a `def test_...` below it is not defined yet when the
runner collects `globals()`, and a hand list in the block never names it. 13
tests in 4 files never ran that way (tests/test_ci_change_areas.py,
tests/test_ci_reusable_workflow_permissions.py,
tests/test_tui_focused_filter_guard.py, tests/test_tui_installers.py, 10 of
them under one hand list), while each file printed PASS.
"""
from __future__ import annotations

import ast
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def _is_main_guard(node: ast.stmt) -> bool:
    return (
        isinstance(node, ast.If)
        and isinstance(node.test, ast.Compare)
        and isinstance(node.test.left, ast.Name)
        and node.test.left.id == "__name__"
        and len(node.test.comparators) == 1
        and isinstance(node.test.comparators[0], ast.Constant)
        and node.test.comparators[0].value == "__main__"
    )


def tests_after_main(source: str) -> list[tuple[int, str]]:
    """(line, name) of every top-level test function after the first main guard."""
    try:
        tree = ast.parse(source)
    except (SyntaxError, ValueError):
        return []
    found: list[tuple[int, str]] = []
    guarded = False
    for node in tree.body:
        if not guarded:
            guarded = _is_main_guard(node)
            continue
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name.startswith("test_"):
            found.append((node.lineno, node.name))
    return found


def _test_files() -> list[str]:
    listed = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", "*.py"],
        check=True, capture_output=True, text=True,
    ).stdout.split("\0")
    return [
        path for path in listed
        if path and (Path(path).name.startswith("test_") or path.endswith("_test.py"))
    ]


def test_detector_finds_a_test_after_the_main_guard() -> None:
    source = (
        "def test_before():\n    pass\n\n"
        "if __name__ == '__main__':\n    test_before()\n\n"
        "def helper():\n    pass\n\n"
        "def test_after():\n    pass\n\n"
        "async def test_async_after():\n    pass\n"
    )
    assert tests_after_main(source) == [(10, "test_after"), (13, "test_async_after")]
    assert tests_after_main("def test_a():\n    pass\nif __name__ == '__main__':\n    test_a()\n") == []
    # Only the module's main guard counts, not another `if` or a nested one.
    assert tests_after_main("if DEBUG:\n    pass\ndef test_a():\n    pass\n") == []
    assert tests_after_main("def f():\n    if __name__ == '__main__':\n        pass\ndef test_a():\n    pass\n") == []
    assert tests_after_main("def (:\n") == []


def test_no_tracked_test_file_defines_a_test_after_its_main_guard() -> None:
    offenders = []
    for path in _test_files():
        try:
            source = (ROOT / path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        offenders += [f"{path}:{line}: {name}" for line, name in tests_after_main(source)]
    assert not offenders, (
        "these tests are defined after their file's `if __name__ == \"__main__\":` block, so"
        " `python3 FILE` never runs them; move the block to the end of the file:\n  "
        + "\n  ".join(offenders)
    )


if __name__ == "__main__":
    test_detector_finds_a_test_after_the_main_guard()
    test_no_tracked_test_file_defines_a_test_after_its_main_guard()
    print("PASS: no test is defined after a main guard")
