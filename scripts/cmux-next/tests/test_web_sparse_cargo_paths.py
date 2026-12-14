#!/usr/bin/env python3
"""A web tree's sparse list keeps every path the cmux-tui cargo workspace loads, derived from Cargo.toml, not a fixed list.

    python3 -m unittest scripts/cmux-next/tests/test_web_sparse_cargo_paths.py

`bun run dev` and the webview bundle run gen-github-refs-wasm.mjs, which cargo-builds cmux-github-refs, and cargo loads
every member and path dependency of the cmux-tui workspace first. hot-verify.py's WEB_SPARSE left out cmux-tui/crates/,
so every look's dev server died in protocol:codegen (2026-12-10: cmux#75115, cmux#79363, cmux#79007, cmux#78493;
"ENOENT scandir .../web-tree/cmux-tui/crates/cmux-github-refs/src"). This test reads the workspace's members and path
dependencies at test time, so a crate added tomorrow is checked against every sparse list too.
"""
import ast
import os
import re
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
WORKSPACE = REPO / "cmux-tui"
# Each script that checks out a web tree for `bun run dev` or the bundle, and the name of its sparse list.
SPARSE_LISTS = [
    (REPO / "scripts/cmux-next/hot-verify.py", "WEB_SPARSE"),
    (REPO / "scripts/cmux-next/ui-preview-worker.py", "WEB_SPARSE"),
]


def sparse_list(script: Path, name: str) -> list[str]:
    for node in ast.parse(script.read_text()).body:
        if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == name for t in node.targets):
            return list(ast.literal_eval(node.value))
    raise AssertionError(f"{script.name} has no {name}")


def cargo_paths() -> set[str]:
    """Repo-relative dirs of the workspace's members and of every path dependency any member names."""
    root = (WORKSPACE / "Cargo.toml").read_text()
    block = re.search(r"^members\s*=\s*\[(.*?)\]", root, re.S | re.M)
    assert block, "cmux-tui/Cargo.toml has no workspace members"
    dirs = {WORKSPACE}
    dirs |= {(WORKSPACE / m).resolve() for m in re.findall(r'"([^"]+)"', block.group(1))}
    seen = set()
    todo = sorted(dirs)
    while todo:
        crate = todo.pop()
        if crate in seen or not (crate / "Cargo.toml").exists():
            continue
        seen.add(crate)
        for dep in re.findall(r'\bpath\s*=\s*"([^"]+)"', (crate / "Cargo.toml").read_text()):
            target = (crate / dep).resolve()
            if target.suffix:  # [lib] path = "src/x.rs", a file and not a crate
                continue
            dirs.add(target)
            todo.append(target)
    return {os.path.relpath(d, REPO) for d in dirs if REPO in d.parents or d == REPO}


def excluded(path: str, patterns: list[str]) -> bool:
    """git's no-cone sparse rule, last match wins, for the directory forms these lists use."""
    keep = False
    probe = "/" + path.strip("/") + "/"
    for pattern in patterns:
        negate = pattern.startswith("!")
        body = pattern[1:] if negate else pattern
        if body == "/*" or probe.startswith(body if body.endswith("/") else body + "/"):
            keep = not negate
    return not keep


class WebSparseKeepsCargoPaths(unittest.TestCase):
    def test_workspace_has_the_wasm_crate(self):
        self.assertIn("cmux-tui/crates/cmux-github-refs", cargo_paths())

    def test_no_sparse_list_drops_a_cargo_path(self):
        paths = sorted(cargo_paths())
        for script, name in SPARSE_LISTS:
            patterns = sparse_list(script, name)
            dropped = [p for p in paths if excluded(p, patterns)]
            self.assertEqual(dropped, [], f"{script.name} {name} drops cargo paths the dev server's codegen loads")

    def test_rule_catches_the_old_list(self):
        old = ["/*", "!/cmux-next-ios/", "!/web/", "!/cmux-tui/crates/", "!/ghostty/", "!/ghostty-next/"]
        self.assertTrue(excluded("cmux-tui/crates/cmux-github-refs", old))
        self.assertFalse(excluded("cmux-tui", old))


if __name__ == "__main__":
    unittest.main()
