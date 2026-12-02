#!/usr/bin/env python3
"""Compile receipts identify the source inputs and the base-relative changes judged by Clippy.

scripts/ci/compile_rust_inputs_key.py hashes what the compile reads: the selected crates, the crates they reach by
path, the workspace files, the submodules and the job's own files. Both keys include the change against the base,
which determines which lines can fail a pull request. A base update outside those inputs keeps the selected-input key.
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
sys.path.insert(0, str(ROOT / "scripts/ci"))
try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_fixture_spec)
_fixture_spec.loader.exec_module(git_fixture_env)

spec = importlib.util.spec_from_file_location("compile_rust_inputs_key", ROOT / "scripts/ci/compile_rust_inputs_key.py")
inputs_key = importlib.util.module_from_spec(spec)
spec.loader.exec_module(inputs_key)
git_tree = inputs_key.git_tree

WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"
WS = ["cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml"]


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout.strip()


class Repo:
    def __init__(self, root: Path):
        self.root = root
        git_fixture_env.init_repo(root, "-b", "main")
        git(root, "config", "user.email", "t@example.com")
        git(root, "config", "user.name", "t")
        self.write("cmux-tui/Cargo.toml", '[workspace]\nresolver = "2"\nmembers = ["crates/a", "crates/b", "crates/c"]\n')
        self.write("cmux-tui/Cargo.lock", "# lock 1\n")
        self.write("cmux-tui/rust-toolchain.toml", '[toolchain]\nchannel = "1.95"\n')
        self.crate("a", 'b = { path = "../b" }\n')
        self.crate("b", "")
        self.crate("c", "")
        self.commit()

    def write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def crate(self, name: str, deps: str) -> None:
        self.write(f"cmux-tui/crates/{name}/Cargo.toml",
                   f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\n{deps}')
        self.write(f"cmux-tui/crates/{name}/src/lib.rs", f"pub fn {name}() {{}}\n")

    def commit(self) -> None:
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "x")

    def key(self, names: list[str], base: str = "HEAD") -> str:
        with git_tree.GitTree(self.root) as tree:
            return inputs_key.key(tree, names, WS, inputs_key.change_id(self.root, base, "HEAD"))


class InputsKeyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def test_repository_cargo_config_changes_the_key(self):
        before = self.repo.key(["a"])
        self.repo.write(".cargo/config.toml", '[build]\nrustflags = ["-Dwarnings"]\n')
        self.repo.commit()
        self.assertNotEqual(self.repo.key(["a"]), before)

    def test_a_base_commit_outside_the_inputs_keeps_the_key(self):
        base = git(self.repo.root, "rev-parse", "HEAD")
        git(self.repo.root, "checkout", "-b", "pr")
        self.repo.write("cmux-tui/crates/a/src/lib.rs", "pub fn a_pr() {}\n")
        self.repo.commit()
        before = self.repo.key(["a"], base)
        git(self.repo.root, "checkout", "main")
        self.repo.write("cmux-tui/crates/c/src/lib.rs", "pub fn c() { let _ = 1; }\n")
        self.repo.write("docs/notes.md", "unrelated\n")
        self.repo.commit()
        new_base = git(self.repo.root, "rev-parse", "HEAD")
        git(self.repo.root, "checkout", "pr")
        git(self.repo.root, "merge", "--no-edit", new_base)
        self.assertEqual(self.repo.key(["a"], new_base), before)

    def test_a_change_to_a_path_dependency_changes_the_key(self):
        before = self.repo.key(["a"])
        self.repo.write("cmux-tui/crates/b/src/lib.rs", "pub fn b2() {}\n")
        self.repo.commit()
        self.assertNotEqual(self.repo.key(["a"]), before)

    def test_the_selected_crate_lock_and_toolchain_change_the_key(self):
        for rel, text in (("cmux-tui/crates/a/src/lib.rs", "pub fn a2() {}\n"),
                          ("cmux-tui/Cargo.lock", "# lock 2\n"),
                          ("cmux-tui/rust-toolchain.toml", '[toolchain]\nchannel = "1.96"\n')):
            with self.subTest(rel=rel):
                before = self.repo.key(["a"])
                self.repo.write(rel, text)
                self.repo.commit()
                self.assertNotEqual(self.repo.key(["a"]), before)

    def test_a_different_selection_is_a_different_key(self):
        self.assertNotEqual(self.repo.key(["a"]), self.repo.key(["a", "c"]))
        self.assertEqual(self.repo.key(["c", "a"]), self.repo.key(["a", "c"]))

    def test_the_job_files_change_the_key(self):
        before = self.repo.key(["a"])
        self.repo.write(".github/workflows/cmux-next-fast-gates.yml", "name: x\n")
        self.repo.commit()
        self.assertNotEqual(self.repo.key(["a"]), before)

    def run_key(self, *args: str, scope: str = "a" * 64, toolchain: str = "b" * 64) -> tuple[str, str]:
        # Use files outside the fixture repository so Git never includes them in the change.
        with tempfile.TemporaryDirectory() as output_dir:
            out = Path(output_dir) / "github_output"
            out.touch()
            done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/compile_rust_inputs_key.py"),
                                   "--repo", self.tmp.name, "--scope", scope, "--toolchain", toolchain, *args],
                                  capture_output=True, text=True,
                                  env={**os.environ, "GITHUB_OUTPUT": str(out)})
            self.assertEqual(done.returncode, 0, done.stderr)
            return out.read_text(encoding="utf-8"), done.stderr

    def test_same_merged_tree_with_different_pr_lines_has_different_keys(self):
        self.repo.write("scripts/ci/affected-jobs.json", '{"workspace_inputs": []}\n')
        self.repo.commit()
        before_base_change = git(self.repo.root, "rev-parse", "HEAD")
        source = "cmux-tui/crates/a/src/lib.rs"
        self.repo.write(source, "pub fn base_line() {}\n")
        self.repo.commit()
        after_base_change = git(self.repo.root, "rev-parse", "HEAD")
        self.repo.write(source, "pub fn base_line() {}\npub fn pr_line() {}\n")
        self.repo.commit()
        with tempfile.TemporaryDirectory() as directory:
            names = Path(directory) / "names"
            names.write_text("a\n", encoding="utf-8")
            for scope in (("--merged-tree",), ("--names", str(names))):
                with self.subTest(scope=scope):
                    before, _ = self.run_key(*scope, "--base", before_base_change)
                    after, _ = self.run_key(*scope, "--base", after_base_change)
                    self.assertTrue(before.startswith("key="), before)
                    self.assertTrue(after.startswith("key="), after)
                    self.assertNotEqual(before, after)

    def test_missing_base_is_no_key(self):
        key, diagnostic = self.run_key("--merged-tree", "--base", "refs/heads/missing")
        self.assertEqual(key, "")
        self.assertIn("no key", diagnostic)

    def test_scope_and_toolchain_are_required_inputs_for_both_keys(self):
        self.repo.write("scripts/ci/affected-jobs.json", '{"workspace_inputs": []}\n')
        self.repo.commit()
        with tempfile.TemporaryDirectory() as directory:
            names = Path(directory) / "names"
            names.write_text("a\n", encoding="utf-8")
            for mode in (("--merged-tree",), ("--names", str(names))):
                with self.subTest(mode=mode):
                    args = (*mode, "--base", "HEAD")
                    before, _ = self.run_key(*args)
                    self.assertTrue(before.startswith("key="), before)
                    self.assertNotEqual(before, self.run_key(*args, scope="c" * 64)[0])
                    self.assertNotEqual(before, self.run_key(*args, toolchain="c" * 64)[0])
                    self.assertEqual(self.run_key(*args, scope="")[0], "")
                    self.assertEqual(self.run_key(*args, toolchain="")[0], "")

    def test_an_unknown_package_is_no_key(self):
        self.repo.write("scripts/ci/affected-jobs.json", '{"workspace_inputs": []}\n')
        self.repo.commit()
        with tempfile.TemporaryDirectory() as directory:
            names = Path(directory) / "names"
            names.write_text("nope\n", encoding="utf-8")
            key, diagnostic = self.run_key("--names", str(names), "--base", "HEAD")
        self.assertEqual(key, "")
        self.assertIn("no key", diagnostic)


class WorkflowTest(unittest.TestCase):
    def test_compile_rust_reuses_by_inputs_only_on_a_pull_request_and_skips_only_on_a_hit(self):
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["compile-rust"]["steps"]
        ids = [s.get("id") for s in steps]
        names = [s.get("name") for s in steps]
        at = ids.index("inputs-key")
        self.assertEqual(ids[at + 1], "inputs")
        self.assertLess(names.index("Set up pinned Rust"), at)
        for name in ("Install Linux build dependencies", "Init the ghostty-next submodule (libghostty-vt for ghostty-vt-sys)",
                     "Install zig"):
            self.assertGreater(names.index(name), at + 1)
        tree_key = steps[ids.index("tree-key")]
        self.assertLess(ids.index("compile-size"), ids.index("tree-key"))
        self.assertIn(' --merged-tree --base "$(git rev-parse HEAD^1)"', tree_key["run"])
        self.assertIn("github.event_name == 'pull_request'", tree_key["if"])
        self.assertIn(' --names "$names" --base "$(git rev-parse HEAD^1)"', steps[at]["run"])
        self.assertIn("steps.tree-key.outputs.key != ''", steps[at]["if"])
        self.assertEqual(steps[at + 1]["with"]["job"], "compile-rust-inputs")
        for step in steps[at + 2:]:
            cond = step.get("if", "")
            if "steps.tree.outputs.hit != 'true'" in cond:
                self.assertIn("steps.inputs.outputs.hit != 'true'", cond, step["name"])
        compile_step = next(s for s in steps if s.get("id") == "compile")
        self.assertIn("steps.inputs.outputs.hit != 'true'", compile_step["if"])
        saves = [s for s in steps if s.get("with", {}).get("mode") == "save"]
        self.assertEqual(sorted(s["with"]["job"] for s in saves), ["compile-rust", "compile-rust-inputs"])
        for save in saves:
            self.assertIn("steps.compile.outcome == 'success'", save["if"])
            self.assertIn("steps.compile.outputs.receipt_scope == steps.compile-size.outputs.receipt_scope", save["if"])
            self.assertIn("steps.compile-serial.outputs.receipt_scope == steps.compile-size.outputs.receipt_scope", save["if"])
        for step in (compile_step, steps[ids.index("compile-serial")]):
            self.assertIn("--receipt-scope", step["run"])
            self.assertEqual(step["env"]["CMUX_CLIPPY_BASE_VERDICT"],
                             steps[ids.index("compile-size")]["env"]["CMUX_CLIPPY_BASE_VERDICT"])


if __name__ == "__main__":
    unittest.main()
