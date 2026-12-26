#!/usr/bin/env python3
"""iOS link FFI on Linux reuses a green result of the same inputs on a pull request, and a push always runs.

scripts/ci/ios_link_ffi_inputs_key.py hashes what the two jobs read: cmux-next-ios/rust, the cmux-tui crates its
manifests name by path (with what those read), CmuxMobileKit and the local Swift packages it names, the submodules
and the job's own files. A base commit outside them keeps the key; one inside changes it.
"""
from __future__ import annotations

import importlib.util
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

_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_fixture_spec)
_fixture_spec.loader.exec_module(git_fixture_env)

spec = importlib.util.spec_from_file_location("ios_link_ffi_inputs_key", ROOT / "scripts/ci/ios_link_ffi_inputs_key.py")
key_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(key_mod)
git_tree = key_mod.git_tree

WORKFLOW = ROOT / ".github/workflows/ios-link-ffi-linux.yml"


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout.strip()


def crate(name: str, deps: str = "") -> str:
    return f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n\n[dependencies]\n{deps}'


class Repo:
    FILES = {
        "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["crates/x", "crates/y"]\n',
        "cmux-tui/crates/x/Cargo.toml": crate("x"),
        "cmux-tui/crates/x/src/lib.rs": "pub fn x() {}\n",
        "cmux-tui/crates/y/Cargo.toml": crate("y"),
        "cmux-tui/crates/y/src/lib.rs": "pub fn y() {}\n",
        "cmux-next-ios/rust/Cargo.toml": '[workspace]\nmembers = ["crates/ffi"]\n',
        "cmux-next-ios/rust/crates/ffi/Cargo.toml": crate("ffi", 'x = { path = "../../../../cmux-tui/crates/x" }\n'),
        "cmux-next-ios/rust/crates/ffi/src/lib.rs": "pub fn f() {}\n",
        "cmux-next-ios/CmuxMobileKit/Package.swift": '.package(path: "../../Packages/Shared/P"),\n',
        "Packages/Shared/P/Package.swift": "// P\n",
        "Packages/Shared/Q/Package.swift": "// Q, not named\n",
        "docs/a.md": "a\n",
    }

    def __init__(self, root: Path):
        self.root = root
        git_fixture_env.init_repo(root, "-b", "main")
        git(root, "config", "user.email", "t@example.com")
        git(root, "config", "user.name", "t")
        for rel, text in self.FILES.items():
            self.write(rel, text)

    def write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", rel)

    def key(self, job: str = "linkage", extra: str = "") -> str:
        with git_tree.GitTree(self.root) as tree:
            return key_mod.key(tree, job, extra)


class KeyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_base_commit_outside_the_inputs_keeps_the_key(self):
        before = self.repo.key()
        for rel in ("cmux-tui/crates/y/src/lib.rs", "docs/a.md", "Packages/Shared/Q/Package.swift"):
            self.repo.write(rel, "changed\n")
        self.assertEqual(self.repo.key(), before)

    def test_what_the_jobs_read_changes_the_key(self):
        for rel in ("cmux-tui/crates/x/src/lib.rs", "cmux-next-ios/rust/crates/ffi/src/lib.rs",
                    "Packages/Shared/P/Package.swift", "cmux-next-ios/CmuxMobileKit/Sources/A.swift",
                    ".github/workflows/ios-link-ffi-linux.yml", "scripts/ci/mobile-pair-skew.sh"):
            with self.subTest(rel=rel):
                before = self.repo.key()
                self.repo.write(rel, f"changed {rel}\n")
                self.assertNotEqual(self.repo.key(), before)

    def test_the_job_and_the_nightly_are_in_the_key(self):
        self.assertNotEqual(self.repo.key("linkage"), self.repo.key("pair-skew"))
        self.assertNotEqual(self.repo.key("pair-skew", "a" * 40), self.repo.key("pair-skew", "b" * 40))

    def test_the_crates_named_by_path(self):
        with git_tree.GitTree(self.repo.root) as tree:
            self.assertEqual(key_mod.cmux_tui_crates(tree), ["cmux-tui/crates/x"])
            self.assertEqual(key_mod.swift_packages(tree), ["Packages/Shared/P", "cmux-next-ios/CmuxMobileKit"])


class WorkflowTest(unittest.TestCase):
    def test_both_jobs_reuse_only_on_a_pull_request_and_seed_on_base_push(self):
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name in ("linkage", "pair-skew"):
            with self.subTest(job=name):
                steps = jobs[name]["steps"]
                by_id = {s.get("id"): s for s in steps if s.get("id")}
                self.assertIn("github.event_name == 'pull_request'", by_id["inputs-key"]["if"])
                self.assertIn("github.event_name == 'push'", by_id["inputs-key"]["if"])
                self.assertEqual(by_id["inputs"]["with"]["mode"], "restore")
                self.assertIn("github.event_name == 'pull_request'", by_id["inputs"]["if"])
                self.assertIn("steps.inputs.outputs.hit != 'true'", by_id["tested"]["if"])
                saves = [s for s in steps if s.get("with", {}).get("mode") == "save"]
                self.assertEqual(len(saves), 1)
                self.assertIn("steps.tested.outcome == 'success'", saves[0]["if"])
                self.assertIn("github.event_name == 'pull_request'", saves[0]["if"])
                self.assertIn("github.event_name == 'push'", saves[0]["if"])
                self.assertEqual(saves[0]["with"]["job"], by_id["inputs"]["with"]["job"])
                self.assertIn("next-cache-writer", jobs[name].get("environment", ""))
                self.assertIn("github.event_name == 'push'", jobs[name].get("environment", ""))

    def test_pair_skew_skips_swift_and_uses_sparse_nightly_checkout(self):
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["pair-skew"]["steps"]
        self.assertFalse(any("ensure-swift.sh" in str(s.get("run", "")) for s in steps))
        nightly_co = [s for s in steps if s.get("with", {}).get("path") == ".nightly-tree"]
        self.assertEqual(len(nightly_co), 1)
        self.assertIn("cmux-next-ios/rust", nightly_co[0]["with"].get("sparse-checkout", ""))


if __name__ == "__main__":
    unittest.main()
