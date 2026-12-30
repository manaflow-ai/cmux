#!/usr/bin/env python3
"""Parity and mock-safety tests for .github/scripts Wave 1 optimizations."""
from __future__ import annotations

import hashlib
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent


def _load(rel: str, name: str):
    spec = importlib.util.spec_from_file_location(name, HERE / rel)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


ios_link_ffi_key = _load("ios_link_ffi_key.py", "ios_link_ffi_key_w1")
sync_producers = _load("sync_reviewed_release_producers.py", "sync_producers_w1")
stable_resume = _load("stable_resume.py", "stable_resume_w1")
nightly_sm = _load("nightly/nightly_state_machine.py", "nightly_sm_w1")


def _init_repo(repo: Path, files: dict[str, str]) -> None:
    env = dict(
        os.environ,
        GIT_AUTHOR_NAME="t",
        GIT_AUTHOR_EMAIL="t@t",
        GIT_COMMITTER_NAME="t",
        GIT_COMMITTER_EMAIL="t@t",
    )
    subprocess.run(["git", "init", "-q"], cwd=repo, env=env, check=True, capture_output=True)
    for rel, text in files.items():
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
    subprocess.run(["git", "add", "."], cwd=repo, env=env, check=True, capture_output=True)
    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, env=env, check=True, capture_output=True)


class GitHubScriptsWave1Tests(unittest.TestCase):
    def test_ios_link_ffi_key_skips_dev_deps_and_unbuilt_tests_but_keeps_included_fixtures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            files = {
                "ws/Cargo.toml": (
                    '[workspace]\nmembers = ["crates/app", "crates/dep", "crates/devonly"]\n'
                    '[workspace.dependencies]\ndep = { path = "crates/dep" }\n'
                    'devonly = { path = "crates/devonly" }\n'
                ),
                "ws/crates/app/Cargo.toml": (
                    '[package]\nname = "app"\nversion = "0.1.0"\n'
                    '[dependencies]\ndep = { workspace = true }\n'
                    '[dev-dependencies]\ndevonly = { workspace = true }\n'
                    '[[test]]\nname = "it"\npath = "tests/it/main.rs"\n'
                ),
                "ws/crates/app/src/lib.rs": "pub fn app() {}\n",
                "ws/crates/app/tests/it/main.rs": "#[test] fn t1() {}\n",
                "ws/crates/app/benches/b.rs": "fn main() {}\n",
                "ws/crates/app/examples/e.rs": "fn main() {}\n",
                "ws/crates/dep/Cargo.toml": '[package]\nname = "dep"\nversion = "0.1.0"\n',
                "ws/crates/dep/src/lib.rs": 'pub const FIX: &str = include_str!("../tests/fixture.txt");\n',
                "ws/crates/dep/tests/fixture.txt": "v1\n",
                "ws/crates/devonly/Cargo.toml": '[package]\nname = "devonly"\nversion = "0.1.0"\n',
                "ws/crates/devonly/src/lib.rs": "pub fn d() {}\n",
            }
            _init_repo(repo, files)

            base_batched = ios_link_ffi_key.key(str(repo), "HEAD", "ws/crates/app", [])
            with mock.patch.object(ios_link_ffi_key, "_can_batch", return_value=False):
                base_unbatched = ios_link_ffi_key.key(str(repo), "HEAD", "ws/crates/app", [])
            self.assertEqual(base_batched, base_unbatched)
            self.assertNotIn("ws/crates/devonly", ios_link_ffi_key.crate_dirs(str(repo), "HEAD", "ws/crates/app"))

            def commit_edits(updates: dict[str, str], msg: str) -> None:
                for rel, content in updates.items():
                    (repo / rel).write_text(content, encoding="utf-8")
                subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True, stdout=subprocess.DEVNULL)
                subprocess.run(
                    ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", msg],
                    check=True, stdout=subprocess.DEVNULL,
                )

            # Editing app tests/, benches/, examples/ and devonly crate keeps key identical.
            commit_edits({
                "ws/crates/app/tests/it/main.rs": "#[test] fn t2() {}\n",
                "ws/crates/app/benches/b.rs": "fn main() { let _ = 1; }\n",
                "ws/crates/app/examples/e.rs": "fn main() { let _ = 2; }\n",
                "ws/crates/devonly/src/lib.rs": "pub fn d() -> u8 { 1 }\n",
            }, "test-and-devonly")
            after_test = ios_link_ffi_key.key(str(repo), "HEAD", "ws/crates/app", [])
            self.assertEqual(base_batched, after_test)

            # Editing dep/tests/fixture.txt (referenced by include_str!) MUST invalidate key.
            commit_edits({"ws/crates/dep/tests/fixture.txt": "v2\n"}, "included-fixture")
            after_fixture = ios_link_ffi_key.key(str(repo), "HEAD", "ws/crates/app", [])
            self.assertNotEqual(base_batched, after_fixture)

    def test_ios_link_ffi_key_batched_matches_unbatched_and_mock_safety(self) -> None:
        files = {
            "ws/rust-toolchain.toml": '[toolchain]\nchannel = "1.90.0"\n',
            "ws/Cargo.toml": (
                '[workspace]\nmembers = ["crates/*"]\n'
                '[workspace.dependencies]\nshared = { path = "crates/shared" }\n'
                '[workspace.dependencies.extra]\npath = "crates/extra"\n'
            ),
            "ws/crates/app/Cargo.toml": (
                '[package]\nname = "app"\n'
                '[dependencies]\nshared.workspace = true\nextra = { workspace = true }\n'
                'local = { path = "../local" }\n'
            ),
            "ws/crates/app/src/lib.rs": "pub fn app() {}\n",
            "ws/crates/shared/Cargo.toml": '[package]\nname = "shared"\n',
            "ws/crates/shared/src/lib.rs": "pub fn shared() {}\n",
            "ws/crates/extra/Cargo.toml": '[package]\nname = "extra"\n',
            "ws/crates/extra/src/lib.rs": "pub fn extra() {}\n",
            "ws/crates/local/Cargo.toml": '[package]\nname = "local"\n',
            "ws/crates/local/src/lib.rs": "pub fn local() {}\n",
            "ws/crates/unused/Cargo.toml": '[package]\nname = "unused"\n',
            "ws/crates/unused/src/lib.rs": "pub fn unused() {}\n",
        }
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo, files)
            batched = ios_link_ffi_key.key(str(repo), "HEAD", "ws/crates/app", ["xcode=16"])
            with mock.patch.object(ios_link_ffi_key, "_can_batch", return_value=False):
                unbatched = ios_link_ffi_key.key(str(repo), "HEAD", "ws/crates/app", ["xcode=16"])
            self.assertEqual(batched, unbatched)
            self.assertIn("extra xcode=16", batched[1])
            self.assertTrue(any("ws/crates/shared" in ln for ln in batched[1]))
            self.assertTrue(any("ws/crates/extra" in ln for ln in batched[1]))
            self.assertTrue(any("ws/crates/local" in ln for ln in batched[1]))
            self.assertFalse(any("ws/crates/unused" in ln for ln in batched[1]))

            # Mock safety: patching object_id disables _can_batch
            with mock.patch.object(ios_link_ffi_key, "object_id", return_value=None):
                self.assertFalse(ios_link_ffi_key._can_batch())

    def test_sync_reviewed_release_producers_batched_and_error_parity(self) -> None:
        files = {p: f"# content for {p}\n" for p in sync_producers.PRODUCER_FILES}
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _init_repo(repo, files)
            batched = sync_producers.read_producer_blobs(repo, "HEAD")
            with mock.patch.object(sync_producers, "_subprocess_run_is_real", return_value=False):
                unbatched = sync_producers.read_producer_blobs(repo, "HEAD")
            self.assertEqual(batched, unbatched)

        # Missing file produces the exact ValueError with file path
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            partial = {p: "x\n" for p in sync_producers.PRODUCER_FILES[:-1]}
            _init_repo(repo, partial)
            with self.assertRaises(ValueError) as ctx:
                sync_producers.read_producer_blobs(repo, "HEAD")
            self.assertIn(sync_producers.PRODUCER_FILES[-1], str(ctx.exception))

    def test_stable_resume_git_blob_sha1_matches_git_hash_object(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "sample.yml"
            p.write_bytes(b"name: test\nvalue: 123\n\x00binary-tail\n")
            expected = subprocess.check_output(["git", "hash-object", str(p)], text=True, timeout=10).strip()
            self.assertEqual(stable_resume._git_blob_sha1(p), expected)
            # Mock safety: patched check_output is respected
            with mock.patch.object(stable_resume.subprocess, "check_output", return_value="a" * 40 + "\n") as m_co:
                self.assertEqual(stable_resume._git_blob_sha1(p), "a" * 40)
                m_co.assert_called_once()

    def test_nightly_state_machine_sha256_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "blob.bin"
            payload = (b"cmux-nightly-digest-block-" * 50000) + b"end"
            p.write_bytes(payload)
            expected = hashlib.sha256(payload).hexdigest()
            self.assertEqual(nightly_sm._sha256_file(p), expected)


if __name__ == "__main__":
    unittest.main()
