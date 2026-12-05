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

    def key(self, names: list[str]) -> str:
        with git_tree.GitTree(self.root) as tree:
            return inputs_key.key(tree, names, WS)


class InputsKeyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_base_commit_outside_the_inputs_keeps_the_key(self):
        before = self.repo.key(["a"])
        self.repo.write("cmux-tui/crates/c/src/lib.rs", "pub fn c() { let _ = 1; }\n")
        self.repo.write("docs/notes.md", "unrelated\n")
        self.repo.commit()
        self.assertEqual(self.repo.key(["a"]), before)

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
                               str(names), "--repo", self.tmp.name], capture_output=True, text=True,
                              env={**os.environ, "GITHUB_OUTPUT": str(out)})
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("no key", done.stderr)
        self.assertNotIn("key=", out.read_text(encoding="utf-8"))


class WorkflowTest(unittest.TestCase):
    def test_compile_rust_reuses_by_inputs_only_on_a_pull_request_and_skips_only_on_a_hit(self):
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["compile-rust"]["steps"]
        ids = [s.get("id") for s in steps]
        names = [s.get("name") for s in steps]
        at = ids.index("inputs-key")
        self.assertEqual(ids[at + 1], "inputs")
        self.assertLess(names.index("Set up pinned Rust"), at)
        self.assertIn("github.event_name == 'pull_request'", steps[at]["if"])
        self.assertEqual(steps[at + 1]["with"]["job"], "compile-rust-inputs")
        setup = [
            "Install Linux build dependencies",
            "Init the ghostty-next submodule (libghostty-vt for ghostty-vt-sys)",
            "Install zig",
        ]
        for name in setup:
            index = names.index(name)
            self.assertLess(at + 1, index)
            self.assertLess(index, ids.index("compile"))
            self.assertIn("steps.tree.outputs.hit != 'true'", steps[index]["if"])
            self.assertIn("steps.inputs.outputs.hit != 'true'", steps[index]["if"])
        self.assertEqual(sorted(setup, key=names.index), setup)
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
            self.assertIn("github.event_name == 'pull_request'", save["if"])

    def test_installing_zig_keeps_the_pinned_cargo_and_the_selected_zig(self):
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["compile-rust"]["steps"]
        install_step = next(step for step in steps if step.get("name") == "Install zig")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pinned = root / "pinned"
            shared = root / "shared"
            for directory in (pinned, shared):
                directory.mkdir()
                for tool in ("cargo", "zig"):
                    executable = directory / tool
                    executable.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
                    executable.chmod(0o755)

            (root / "scripts").mkdir()
            (root / "scripts/ci").symlink_to(ROOT / "scripts/ci", target_is_directory=True)
            installer = root / "scripts/install-zig-ci.sh"
            installer.write_text(
                '#!/bin/bash\nprintf "%s\\n" "$SHARED" >> "$GITHUB_PATH"\n'
                'printf "CMUX_ZIG=%s/zig\\n" "$SHARED" >> "$GITHUB_ENV"\n',
                encoding="utf-8",
            )
            installer.chmod(0o755)
            path_file = root / "github-path"
            env = {**os.environ, "PATH": f"{pinned}{os.pathsep}{os.environ['PATH']}",
                   "GITHUB_PATH": str(path_file), "GITHUB_ENV": str(root / "github-env"),
                   "RUNNER_TEMP": tmp, "RUNNER_OS": "Linux", "SHARED": str(shared)}
            subprocess.run(["bash", "-e", "-o", "pipefail", "-c", install_step["run"]],
                           cwd=root, env=env, check=True, capture_output=True, text=True)

            additions = path_file.read_text(encoding="utf-8").splitlines()
            env["PATH"] = os.pathsep.join([*reversed(additions), env["PATH"]])
            cargo, zig = subprocess.check_output(["bash", "-c", "command -v cargo\ncommand -v zig"],
                                                 env=env, text=True).splitlines()
            self.assertEqual(Path(cargo), pinned / "cargo")
            self.assertEqual(Path(zig).resolve(), shared / "zig")


if __name__ == "__main__":
    unittest.main()
