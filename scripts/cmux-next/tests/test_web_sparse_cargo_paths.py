#!/usr/bin/env python3
"""Web tree sparse lists keep every cmux-tui path that webviews codegen and wasm generation read.

    python3 -m unittest scripts/cmux-next/tests/test_web_sparse_cargo_paths.py

`gen-github-refs-wasm.mjs` builds `cmux-github-refs` standalone (cmux#79487), never through the
`cmux-tui/Cargo.toml` workspace manifest, and `hot-verify.py`'s `seed_github_refs_wasm` builds it
standalone for pre-#79487 commits too. So `hot-verify.py`'s `WEB_SPARSE` only needs the crate,
`cmux-tui/Cargo.toml`, `cmux-tui/rust-toolchain.toml`, and the protocol specs (12 files instead of
~19,377). `ui-preview-worker.py` still keeps the whole `cmux-tui` workspace.
"""
import ast
import os
import re
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
WORKSPACE = REPO / "cmux-tui"
HOT_VERIFY = REPO / "scripts/cmux-next/hot-verify.py"
UI_PREVIEW = REPO / "scripts/cmux-next/ui-preview-worker.py"
GEN_WASM = REPO / "webviews/scripts/gen-github-refs-wasm.mjs"
# Paths under cmux-tui/ that webviews postinstall, protocol:codegen, and seed_github_refs_wasm read.
HOT_VERIFY_REQUIRED_TUI_PATHS = (
    "cmux-tui/Cargo.toml",
    "cmux-tui/rust-toolchain.toml",
    "cmux-tui/crates/cmux-github-refs/Cargo.toml",
    "cmux-tui/crates/cmux-github-refs/src/lib.rs",
    "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
    "cmux-tui/crates/cmux-pane-protocol/spec/pane-protocol.json",
)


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


def _glob_to_regex(glob: str) -> re.Pattern[str]:
    i, n = 0, len(glob)
    out = ["^"]
    while i < n:
        if glob[i:i + 3] == "**/":
            out.append("(?:.*/)?")
            i += 3
        elif glob[i:i + 2] == "**":
            out.append(".*")
            i += 2
        elif glob[i] == "*":
            out.append("[^/]*")
            i += 1
        elif glob[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(glob[i]))
            i += 1
    out.append("$")
    return re.compile("".join(out))


def excluded(path: str, patterns: list[str]) -> bool:
    """git's no-cone sparse rule, last match wins, for repo-relative file or directory paths."""
    keep = False
    probe = path.strip("/")
    for pattern in patterns:
        line = pattern.strip()
        if not line or line.startswith("#"):
            continue
        negate = line.startswith("!")
        body = line[1:] if negate else line
        if body == "/*":
            keep = not negate
            continue
        dir_only = body.endswith("/")
        anchored = "/" in body.rstrip("/")
        clean = body.lstrip("/").rstrip("/")
        base = _glob_to_regex(clean).pattern[1:-1]
        if dir_only:
            rx = re.compile((f"^{base}(?:/.*)?$" if anchored else f"^(?:.*/)?{base}(?:/.*)?$"))
        else:
            rx = re.compile((f"^{base}(?:/.*)?$" if anchored else f"^(?:.*/)?{base}(?:/.*)?$"))
        if rx.match(probe):
            keep = not negate
    return not keep


class WebSparseKeepsCargoPaths(unittest.TestCase):
    def test_workspace_has_the_wasm_crate(self):
        self.assertIn("cmux-tui/crates/cmux-github-refs", cargo_paths())

    def test_wasm_generator_stays_standalone(self):
        gen = GEN_WASM.read_text()
        self.assertIsNone(
            re.search(r'["\']--manifest-path["\']\s*,\s*join\(\s*tui\s*,\s*["\']Cargo\.toml["\']\s*\)', gen),
            "gen-github-refs-wasm.mjs must build standalone without loading the full cmux-tui workspace",
        )

    def test_hot_verify_web_sparse_keeps_required_tui_paths_and_drops_unrelated_crates(self):
        patterns = sparse_list(HOT_VERIFY, "WEB_SPARSE")
        dropped = [p for p in HOT_VERIFY_REQUIRED_TUI_PATHS if excluded(p, patterns)]
        self.assertEqual(dropped, [], "hot-verify.py WEB_SPARSE drops cmux-tui inputs needed by webviews")
        self.assertTrue(excluded("cmux-tui/crates/cmux-daemon/src/main.rs", patterns))

    def test_ui_preview_worker_web_sparse_keeps_cargo_paths(self):
        paths = sorted(cargo_paths())
        patterns = sparse_list(UI_PREVIEW, "WEB_SPARSE")
        dropped = [p for p in paths if excluded(p, patterns)]
        self.assertEqual(dropped, [], "ui-preview-worker.py WEB_SPARSE drops cargo paths")

    def test_rule_catches_the_old_list(self):
        old = ["/*", "!/cmux-next-ios/", "!/web/", "!/cmux-tui/crates/", "!/ghostty/", "!/ghostty-next/"]
        self.assertTrue(excluded("cmux-tui/crates/cmux-github-refs", old))
        self.assertFalse(excluded("cmux-tui", old))


if __name__ == "__main__":
    unittest.main()
