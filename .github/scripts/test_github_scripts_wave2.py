#!/usr/bin/env python3
"""Parity and edge-case tests for .github/scripts Wave 2 optimizations."""

from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


spec_changed = _load("gh_w2_spec_changed", "cmux-tui-spec-changed.py")
fmt_changed = _load("gh_w2_fmt_changed", "cmux-tui-fmt-changed.py")
rust_ws = _load("gh_w2_rust_workspaces", "rust-workspaces.py")
clippy_changed = _load("gh_w2_clippy_changed", "cmux-tui-clippy-changed.py")


class SpecChangedTests(unittest.TestCase):
    def test_push_paths_and_cached_glob_parity(self) -> None:
        workflow = """name: ci
on:
  pull_request:
    branches: [main]
  push:
    paths:
      - "cmux-tui/**"
      - "scripts/ci/*.py"
      # comment inside paths
      - "Cargo.lock"
  workflow_dispatch:
"""
        globs = spec_changed.push_paths(workflow)
        self.assertEqual(globs, ["cmux-tui/**", "scripts/ci/*.py", "Cargo.lock"])
        self.assertTrue(spec_changed.matches("cmux-tui/**", "cmux-tui/crates/a/src/lib.rs"))
        self.assertTrue(spec_changed.matches("scripts/ci/*.py", "scripts/ci/foo.py"))
        self.assertFalse(spec_changed.matches("scripts/ci/*.py", "scripts/ci/sub/foo.py"))
        self.assertTrue(spec_changed.matches("Cargo.lock", "Cargo.lock"))
        self.assertFalse(spec_changed.matches("Cargo.lock", "cmux-tui/Cargo.lock"))


class FmtChangedTests(unittest.TestCase):
    def test_touched_and_it_test_files_edge_cases(self) -> None:
        known = {"cmux-tui/crates/a", "cmux-tui/crates/b"}
        boundaries = known | {"cmux-tui", "cmux-tui/crates/deleted"}
        paths = [
            "cmux-tui/crates/a/src/lib.rs",
            "cmux-tui/crates/a/.rs",
            ".rs",
            "cmux-tui/vendor/v/src/lib.rs",
            "cmux-tui/crates/deleted/src/lib.rs",
            "cmux-tui/crates/b/Cargo.toml",
        ]
        self.assertEqual(fmt_changed.touched(paths, known, boundaries), {"cmux-tui/crates/a", "cmux-tui/crates/b"})
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tests_dir = root / "cmux-tui/crates/a/tests"
            (tests_dir / "it").mkdir(parents=True)
            (tests_dir / "it/main.rs").write_text("fn main() {}\n", encoding="utf-8")
            (tests_dir / "b.rs").write_text("", encoding="utf-8")
            (tests_dir / "a.rs").write_text("", encoding="utf-8")
            (tests_dir / "note.txt").write_text("", encoding="utf-8")
            self.assertEqual(
                fmt_changed.it_test_files(root, "cmux-tui/crates/a"),
                [str(tests_dir / "a.rs"), str(tests_dir / "b.rs")],
            )


class RustWorkspacesTests(unittest.TestCase):
    def test_owns_any_matches_naive_owns(self) -> None:
        tree = object.__new__(rust_ws.Tree)
        tree.manifests = {
            ".": {"workspace": {"members": ["a", "b"], "exclude": ["nested", "a/sub"]}},
            "a": {"package": {"name": "a"}},
            "a/sub": {"workspace": {"members": ["x"]}, "package": {"name": "sub"}},
            "a/sub/x": {"package": {"name": "x"}},
            "b": {"package": {"name": "b"}},
            "nested": {"package": {"name": "nested"}},
        }
        tree._excludes_cache = {}
        tree._sub_roots = {}
        tree._roots = tree.roots()
        dirs_sets = [
            {"."},
            {"a", "b"},
            {".", "a/sub"},
            {"a", "a/sub/x"},
            {"nested", "a/Cargo.toml"},
        ]
        sample_paths = [
            ".",
            "README.md",
            "a/src/lib.rs",
            "a/Cargo.toml",
            "a/sub/src/lib.rs",
            "a/sub/x/src/lib.rs",
            "b/src/main.rs",
            "nested/src/lib.rs",
            "other/file.rs",
        ]
        for dirs in dirs_sets:
            for path in sample_paths:
                naive = any(tree.owns(d, path) for d in dirs)
                fast = tree._owns_any(dirs, path)
                self.assertEqual(fast, naive, f"dirs={dirs} path={path}")

    def test_workspace_above_and_excluded(self) -> None:
        tree = object.__new__(rust_ws.Tree)
        tree.manifests = {
            ".": {"workspace": {"members": ["crates/*"], "exclude": ["crates/ex/"]}},
            "crates/ok": {"package": {"name": "ok"}},
            "crates/ex": {"package": {"name": "ex"}},
            "crates/ex/deep": {"package": {"name": "deep"}},
        }
        tree._excludes_cache = {}
        self.assertIsNone(tree.workspace_above("."))
        self.assertEqual(tree.workspace_above("crates/ok"), ".")
        self.assertEqual(tree.workspace_above("crates/ex/deep"), ".")
        self.assertFalse(tree.excluded(".", "crates/ok"))
        self.assertTrue(tree.excluded(".", "crates/ex"))
        self.assertTrue(tree.excluded(".", "crates/ex/deep"))


class ClippyChangedTests(unittest.TestCase):
    def test_keep_packages_and_head_features_and_acpmux_shard(self) -> None:
        lines = [
            json.dumps({"reason": "compiler-artifact", "package_id": "path+file:///repo/crates/foo#0.1.0", "features": ["f1", "default"]}) + "\n",
            json.dumps({"reason": "compiler-artifact", "package_id": "path+file:///repo/crates/acpmux#0.1.0", "features": ["default", "hub-carrier"]}) + "\n",
            json.dumps({"reason": "compiler-artifact", "package_id": "registry+https://x#serde@1.0.0", "features": ["derive"]}) + "\n",
            json.dumps({"reason": "compiler-message", "package_id": "path+file:///repo/crates/foo#0.1.0", "message": {"level": "warning"}}) + "\n",
            json.dumps({"reason": "compiler-message", "package_id": "registry+https://x#serde@1.0.0", "message": {"level": "warning"}}) + "\n",
            json.dumps({"reason": "build-finished", "success": True}) + "\n",
            "{not valid json \"package_id\": \"foo\"}\n",
        ]
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "clippy.jsonl"
            p.write_text("".join(lines), encoding="utf-8")
            self.assertEqual(
                clippy_changed.head_features(p, ["foo", "acpmux"]),
                ["--no-default-features", "--features", "acpmux/default,acpmux/hub-carrier,foo/default,foo/f1"],
            )
            self.assertEqual(
                clippy_changed.acpmux_shard_features(["cargo", "clippy", "--workspace"], lines),
                ["--features", "acpmux/hub-carrier"],
            )
            clippy_changed.keep_packages(p, {"foo"})
            kept = p.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(kept), 4)
            self.assertIn("crates/foo", kept[0])
            self.assertIn("crates/foo", kept[1])
            self.assertIn("build-finished", kept[2])
            self.assertEqual(kept[3], "{not valid json \"package_id\": \"foo\"}")

    def test_trusted_base_reds_batches_tree_oids_calls(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            verdict = Path(tmp) / "verdict.json"
            verdict.write_text(json.dumps({
                "version": clippy_changed.VERDICT_VERSION,
                "complete": True,
                "sha": "a" * 40,
                "red": {
                    "crate_a": {"inputs": {"cmux-tui/crates/a": "111"}, "file_oids": {"cmux-tui/crates/a/src/lib.rs": "aaa"}},
                    "crate_b": {"inputs": {"cmux-tui/crates/b": "222"}, "file_oids": {"cmux-tui/crates/b/src/lib.rs": "bbb"}},
                    "crate_c": {"inputs": {"cmux-tui/crates/c": "333"}, "file_oids": {"cmux-tui/crates/c/src/lib.rs": "ccc"}},
                },
            }), encoding="utf-8")
            workspace = {"cmux-tui/crates/a": "crate_a", "cmux-tui/crates/b": "crate_b", "cmux-tui/crates/c": "crate_c"}
            calls = []

            def fake_tree_oids(repo, rev, paths):
                calls.append(list(paths))
                return {
                    "cmux-tui/crates/a": "111",
                    "cmux-tui/crates/b": "999",
                    "cmux-tui/crates/c": "888",
                    "cmux-tui/crates/b/src/lib.rs": "bbb",
                    "cmux-tui/crates/c/src/lib.rs": "zzz",
                }

            ok_proc = subprocess.CompletedProcess([], 0)
            with mock.patch.dict(os.environ, {"CMUX_CLIPPY_BASE_VERDICT": str(verdict)}), \
                 mock.patch.object(clippy_changed.subprocess, "run", return_value=ok_proc), \
                 mock.patch.object(clippy_changed, "tree_oids", side_effect=fake_tree_oids):
                trusted, sha = clippy_changed.trusted_base_reds(Path(tmp), "b" * 40, workspace)
            self.assertEqual(sha, "a" * 40)
            self.assertEqual(sorted(trusted), ["crate_a", "crate_b"])
            self.assertEqual(len(calls), 2)
            self.assertEqual(calls[0], ["cmux-tui/crates/a", "cmux-tui/crates/b", "cmux-tui/crates/c"])
            self.assertEqual(calls[1], ["cmux-tui/crates/b/src/lib.rs", "cmux-tui/crates/c/src/lib.rs"])


if __name__ == "__main__":
    unittest.main()
