#!/usr/bin/env python3
"""Fail a workflow whose sparse checkout lists a scripts/ci script but not a sibling it imports.

A workflow that checks out one script by hand (`sparse-checkout: scripts/ci/x.py`) breaks the day
x.py imports a sibling module (`from y import z`, y = scripts/ci/y.py) the list does not name. When
that import sits on a rare path (a refused or rate-limited GitHub call), the job is green until the
first refusal and then fails every run: from 2026-12-01 the "cmux NEXT post-merge batch tick"
(cmux-next-post-merge-dispatch.yml) ended "ModuleNotFoundError: No module named 'github_refusal'"
on every tick a GitHub read was refused, because the checkout held post_merge_batch.py alone.

This reads every non-cone sparse-checkout list in .github/workflows, follows each listed top-level
scripts/ci script's sibling imports transitively, and names each sibling the list neither names nor
covers with a pattern (`/scripts/ci/*.py`, `scripts/ci/`; a later `!pattern` uncovers, as in git). A
script matched by a glob (`scripts/ci/post_merge*.py`) is followed like a named one. An import inside `try:` that catches
ImportError (or a parent of it) has a fallback and is not counted. A listed script missing from this
checkout (one taken from another branch) is skipped: list its directory (`/scripts/ci/*.py`) instead.
"""

from __future__ import annotations

import argparse
import ast
import fnmatch
import re
import sys
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github/workflows"
SCRIPTS = "scripts/ci"
# A `sparse-checkout: |` block: its indented lines up to the next key or a dedent.
BLOCK = re.compile(r"^(?P<indent>[ \t]*)sparse-checkout: *\|[^\n]*\n(?P<body>(?:(?P=indent)[ \t]+[^\n]*\n|[ \t]*\n)+)",
                   re.MULTILINE)
CATCHES_IMPORT_ERROR = {"ImportError", "ModuleNotFoundError", "Exception", "BaseException"}


def sparse_lists(text: str) -> list[tuple[int, list[str]]]:
    """Each sparse-checkout block's line number and its patterns (comments and blanks dropped)."""
    found = []
    for match in BLOCK.finditer(text):
        patterns = [line.split(" #")[0].strip() for line in match.group("body").splitlines()]
        found.append((text.count("\n", 0, match.start()) + 1, [p for p in patterns if p and not p.startswith("#")]))
    return found


@lru_cache(maxsize=None)
def _regex(pattern: str) -> re.Pattern[str]:
    """A gitignore pattern (as non-cone sparse checkout reads it) as a regex over one repo path."""
    anchored = "/" in pattern.rstrip("/")  # a slash at the start or in the middle anchors it to the root
    body = pattern.strip("/") if anchored else pattern.rstrip("/")
    out, i = [], 0
    while i < len(body):
        if body[i] == "\\" and i + 1 < len(body):  # `\!`, `\ `, `\*`: the next character as itself
            out.append(re.escape(body[i + 1]))
            i += 2
        elif body.startswith("**/", i):
            out.append("(?:[^/]*/)*")  # zero or more directories
            i += 3
        elif body.startswith("/**", i) and i + 3 == len(body):
            out.append("/.*")
            i += 3
        elif body[i] == "*":
            out.append("[^/]*")
            i += 1
        elif body[i] == "?":
            out.append("[^/]")
            i += 1
        elif body[i] == "[" and "]" in body[i + 2:]:
            close = body.index("]", i + 2)
            inner = body[i + 1:close]
            out.append("[" + ("^" + inner[1:] if inner[:1] == "!" else inner).replace("\\", "\\\\") + "]")
            i = close + 1
        else:
            out.append(re.escape(body[i]))
            i += 1
    return re.compile(("" if anchored else "(?:.*/)?") + "".join(out) + r"\Z")


def _matches(path: str, raw: str) -> bool:
    """Whether the pattern matches the path or a directory above it (a matched directory brings its contents)."""
    dir_only = raw.endswith("/")
    regex = _regex(raw)
    parts = path.split("/")
    for depth in range(1, len(parts) + 1):
        if depth == len(parts) and dir_only:
            break
        if regex.match("/".join(parts[:depth])):
            return True
    return False


def covered(path: str, patterns: list[str]) -> bool:
    """Whether a non-cone (gitignore-style) pattern list checks out repo path `path`: the last match wins."""
    result = False
    for raw in patterns:
        negated = raw.startswith("!")
        if _matches(path, raw[1:] if negated else raw):
            result = not negated
    return result


def _handler_catches(handler: ast.ExceptHandler) -> bool:
    kinds = handler.type
    if kinds is None:
        return True
    names = kinds.elts if isinstance(kinds, ast.Tuple) else [kinds]
    return any(isinstance(n, ast.Name) and n.id in CATCHES_IMPORT_ERROR for n in names)


def sibling_imports(source: Path, siblings: set[str]) -> dict[str, int]:
    """Sibling module names the file imports with no ImportError fallback, each with its first line."""
    try:
        tree = ast.parse(source.read_text(encoding="utf-8"))
    except (OSError, SyntaxError, ValueError):
        return {}
    guarded: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Try) and any(_handler_catches(h) for h in node.handlers):
            for stmt in node.body:
                guarded.update(id(n) for n in ast.walk(stmt) if isinstance(n, (ast.Import, ast.ImportFrom)))
    found: dict[str, int] = {}
    for node in ast.walk(tree):
        if id(node) in guarded:
            continue
        if isinstance(node, ast.Import):
            names = [alias.name.split(".")[0] for alias in node.names]
        elif isinstance(node, ast.ImportFrom) and node.module and not node.level:
            names = [node.module.split(".")[0]]
        else:
            continue
        for name in names:
            if name in siblings and name != source.stem:
                found.setdefault(name, node.lineno)
    return found


def offenders(workflows: Path, root: Path) -> list[str]:
    scripts = root / SCRIPTS
    siblings = {p.stem for p in scripts.glob("*.py")}
    found = []
    for workflow in sorted(workflows.glob("*.y*ml")):
        text = workflow.read_text(encoding="utf-8")
        for line, patterns in sparse_lists(text):
            # Every top-level script the list checks out, whether named or matched by a glob.
            todo = [name for name in sorted(siblings) if covered(f"{SCRIPTS}/{name}.py", patterns)]
            if not todo or len(todo) == len(siblings):
                continue  # nothing of scripts/ci, or all of it: no sibling can be missing
            seen: set[str] = set()
            while todo:
                name = todo.pop()
                if name in seen or not (scripts / f"{name}.py").is_file():
                    continue
                seen.add(name)
                for sibling, at in sorted(sibling_imports(scripts / f"{name}.py", siblings).items()):
                    if not covered(f"{SCRIPTS}/{sibling}.py", patterns):
                        found.append(f"{workflow.name}:{line}: sparse checkout lists {SCRIPTS}/{name}.py, which imports "
                                     f"{sibling} ({SCRIPTS}/{name}.py:{at}), but not {SCRIPTS}/{sibling}.py")
                    todo.append(sibling)
    return sorted(set(found))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--workflows", type=Path, default=WORKFLOWS)
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args(argv)
    found = offenders(args.workflows, args.root)
    for line in found:
        print(f"::error::{line}; add it to the list, or list /{SCRIPTS}/*.py "
              "(docs: scripts/ci/sparse_sibling_import_lint.py)")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
