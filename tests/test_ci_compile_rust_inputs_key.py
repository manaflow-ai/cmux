#!/usr/bin/env python3
"""compile (changed cmux-tui crates) reuses a green compile of the same inputs, not only of the same merged tree.

scripts/ci/compile_rust_inputs_key.py hashes what the compile reads: the selected crates, the crates they reach by
path, the workspace files, the submodules and the job's own files. A base commit that touches none of them keeps the
key (a base merge, a land-tier label event on a newer base: no second compile); one that touches any of them changes
it. The workflow computes it only on a pull request, and every step after the reuse is skipped only on a hit.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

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
_clippy_spec = importlib.util.spec_from_file_location(
    "cmux_tui_clippy_changed", ROOT / ".github/scripts/cmux-tui-clippy-changed.py")
clippy = importlib.util.module_from_spec(_clippy_spec)
_clippy_spec.loader.exec_module(clippy)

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
            return inputs_key.key(tree, base, names, WS)


class InputsKeyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_base_commit_outside_the_inputs_keeps_the_key(self):
        root = self.repo.root
        base = git(root, "rev-parse", "HEAD")
        source = "cmux-tui/crates/a/src/lib.rs"
        patch_text = "pub fn a2() {}\n"
        self.repo.write(source, patch_text)
        self.repo.commit()
        before = self.repo.key(["a"], base)
        git(root, "checkout", "-b", "advanced-base", base)
        self.repo.write("cmux-tui/crates/c/src/lib.rs", "pub fn c() { let _ = 1; }\n")
        self.repo.write("docs/notes.md", "unrelated\n")
        self.repo.commit()
        advanced = git(root, "rev-parse", "HEAD")
        self.repo.write(source, patch_text)
        self.repo.commit()
        self.assertEqual(self.repo.key(["a"], advanced), before)

    def test_same_source_tree_with_different_lint_ownership_cannot_reuse_either_receipt(self):
        root = self.repo.root
        base = git(root, "rev-parse", "HEAD")
        source = "crates/a/src/lib.rs"
        lint_source = "pub fn a() { let _ = 1; }\n"
        self.repo.write(f"cmux-tui/{source}", lint_source)
        self.repo.commit()
        base_with_lint = git(root, "rev-parse", "HEAD")
        self.repo.write(f"cmux-tui/{source}", lint_source + "pub fn a2() {}\n")
        self.repo.commit()

        lint = {"file": source, "line": 1, "column": 1, "code": "test", "message": "fixture"}
        with redirect_stdout(StringIO()):
            self.assertEqual(clippy.changed_line_lints(root, base, [lint], "a"), 1)
            self.assertEqual(clippy.changed_line_lints(root, base_with_lint, [lint], "a"), 0)
        with git_tree.GitTree(root) as tree:
            self.assertNotEqual(inputs_key.whole_tree_key(tree, base), inputs_key.whole_tree_key(tree, base_with_lint))
        self.assertNotEqual(self.repo.key(["a"], base), self.repo.key(["a"], base_with_lint))

    def test_a_missing_comparison_publishes_no_key(self):
        root = self.repo.root
        out = root / "github_output"
        with patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
            self.assertEqual(inputs_key.main(["--repo", str(root), "--base", "missing", "--whole-tree"]), 0)
        self.assertFalse(out.exists())

    def test_a_pass_that_omitted_a_base_red_dependent_cannot_write_a_receipt(self):
        root = self.repo.root
        base = git(root, "rev-parse", "HEAD")
        self.repo.write("cmux-tui/crates/b/src/lib.rs", "pub fn b2() {}\n")
        self.repo.commit()
        out = root / "github_output"
        workspace = {"cmux-tui/crates/a": "a", "cmux-tui/crates/b": "b"}
        verdict = clippy.ClippyRun(0, [], None, [], 0, 0)
        command = ["--repo", str(root), "--base", base, "--lints-on-changed-lines"]
        with (patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}),
              patch.object(clippy, "workspace_of", return_value=(workspace, {"b": {"a"}}, set(), {}, {}, {})),
              patch.object(clippy, "run_split", return_value=verdict),
              patch.object(clippy, "trusted_base_reds", return_value=({"a": {}}, base)) as base_reds,
              redirect_stdout(StringIO())):
            self.assertEqual(clippy.main(command), 0)
            self.assertFalse(out.exists())
            base_reds.return_value = ({}, base)
            self.assertEqual(clippy.main(command), 0)
        self.assertEqual(out.read_text(encoding="utf-8"), "reusable=true\n")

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

    def test_an_unknown_package_is_no_key(self):
        names = Path(self.tmp.name) / "names"
        names.write_text("nope\n", encoding="utf-8")
        self.repo.write("scripts/ci/affected-jobs.json", '{"workspace_inputs": []}\n')
        self.repo.commit()
        out = Path(self.tmp.name) / "github_output"
        out.write_text("", encoding="utf-8")
        done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/compile_rust_inputs_key.py"), "--names",
                               str(names), "--repo", self.tmp.name, "--base", "HEAD"], capture_output=True, text=True,
                              env={**os.environ, "GITHUB_OUTPUT": str(out)})
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("no key", done.stderr)
        self.assertNotIn("key=", out.read_text(encoding="utf-8"))


class WorkflowTest(unittest.TestCase):
    def test_compile_rust_reuses_by_inputs_only_on_a_pull_request_and_skips_only_on_a_hit(self):
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["compile-rust"]["steps"]
        ids = [s.get("id") for s in steps]
        names = [s.get("name") for s in steps]
        tree = steps[ids.index("tree-key")]
        self.assertIn('compile_rust_inputs_key.py --whole-tree --base "$(git rev-parse HEAD^1)"', tree["run"])
        at = ids.index("inputs-key")
        self.assertIn('compile_rust_inputs_key.py --names "$names" --base "$(git rev-parse HEAD^1)"', steps[at]["run"])
        self.assertEqual(ids[at + 1], "inputs")
        self.assertLess(names.index("Set up pinned Rust"), at)
        self.assertIn("github.event_name == 'pull_request'", steps[at]["if"])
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
            self.assertIn("steps.compile.outputs.reusable == 'true'", save["if"])
            self.assertIn("steps.compile-serial.outcome == 'success' && steps.compile-serial.outputs.reusable == 'true'",
                          save["if"])
            self.assertIn("github.event_name == 'pull_request'", save["if"])


if __name__ == "__main__":
    unittest.main()
