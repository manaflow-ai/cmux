#!/usr/bin/env python3
"""Auth workspace projection keeps only the original lock's exact closure."""
from copy import deepcopy
import hashlib
import tempfile
from pathlib import Path
import sys
import subprocess
from unittest.mock import patch
import tomllib
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from auth_reducer_workspace import (  # noqa: E402
    CRATE_PATH, TABLE, WORKSPACE as WS_DIR, closure, compare_receipt, input_digest,
    prefill_projected_sources, projected_lock, projected_manifest, validate_resolution,
)

REGISTRY = "registry+https://github.com/rust-lang/crates.io-index"


def package(name, version, deps=(), source=REGISTRY):
    return {"name": name, "version": version, "dependencies": list(deps),
            **({"source": source, "checksum": "a" * 64} if source else {})}


LOCK = {"version": 4, "package": [
    package("cmux-auth-coordinator", "0.1.0", ["serde_json"], source=""),
    package("serde_json", "1.2.3", ["serde 1.0.0"]),
    package("serde", "1.0.0"), package("serde", "2.0.0"), package("unrelated", "1.0.0"),
]}
CRATE = '''[package]
name = "cmux-auth-coordinator"
version = "0.1.0"
edition.workspace = true
[dependencies]
serde_json.workspace = true
[lints]
workspace = true
'''
WORKSPACE = '''[workspace]
resolver = "2"
members = ["crates/cmux-auth-coordinator", "crates/unrelated"]
[workspace.package]
edition = "2024"
[workspace.dependencies]
serde_json = "1"
other = "2"
[workspace.lints.rust]
unsafe_op_in_unsafe_fn = "deny"
[profile.dev]
opt-level = 1
[profile.dev.package."*"]
opt-level = 3
'''


class AuthProjection(unittest.TestCase):
    def test_lock_closure_and_canonical_reference(self):
        lock = tomllib.loads(projected_lock(LOCK))
        self.assertEqual(len(lock["package"]), 3)
        self.assertEqual(next(p for p in lock["package"] if p["name"] == "serde_json")["dependencies"], ["serde"])
        validate_resolution(LOCK, lock)

    def test_ambiguous_dependency_refuses(self):
        lock = deepcopy(LOCK)
        lock["package"][1]["dependencies"] = ["serde"]
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            closure(lock)

    def test_checksum_drift_refuses(self):
        lock = tomllib.loads(projected_lock(LOCK))
        next(p for p in lock["package"] if p["name"] == "serde")["checksum"] = "b" * 64
        with self.assertRaisesRegex(ValueError, "checksum drift"):
            validate_resolution(LOCK, lock)

    def test_version_drift_refuses(self):
        lock = tomllib.loads(projected_lock(LOCK))
        next(p for p in lock["package"] if p["name"] == "serde")["version"] = "2.0.0"
        with self.assertRaisesRegex(ValueError, "new package/version/source"):
            validate_resolution(LOCK, lock)

    def test_manifest_retains_inheritance_and_profiles(self):
        actual = tomllib.loads(projected_manifest(WORKSPACE, CRATE))
        original = tomllib.loads(WORKSPACE)
        self.assertEqual(actual["workspace"]["members"], ["crates/cmux-auth-coordinator"])
        self.assertEqual(actual["workspace"]["dependencies"], {"serde_json": "1"})
        for key in ("package", "lints"):
            self.assertEqual(actual["workspace"][key], original["workspace"][key])
        self.assertEqual(actual["profile"], original["profile"])

    def test_new_dependency_requires_review(self):
        with self.assertRaisesRegex(ValueError, "dependency/lint contract changed"):
            projected_manifest(WORKSPACE, CRATE.replace("serde_json.workspace = true", "serde_json.workspace = true\nother.workspace = true"))


class SparseReceipt(unittest.TestCase):
    def test_receipt_requires_identical_inputs_features_tests_and_export(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel in (TABLE, f"{WS_DIR}/Cargo.toml", f"{WS_DIR}/Cargo.lock",
                        f"{WS_DIR}/rust-toolchain.toml", ".cargo/config.toml", f"{CRATE_PATH}/src/lib.rs",
                        "tests/auth_reducer_workspace.py"):
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(rel, encoding="utf-8")
            receipt = {"inputs": input_digest(root), "features": "feature tree",
                       "tests": {"check": 1},
                       "export": hashlib.sha256((root / TABLE).read_bytes()).hexdigest()}
            compare_receipt(root, receipt, "feature tree", {"check": 1})
            for field in receipt:
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, "differs|differ"):
                    compare_receipt(root, {**receipt, field: "changed"}, "feature tree", {"check": 1})
            (root / CRATE_PATH / "src/lib.rs").write_text("different source")
            with self.assertRaisesRegex(ValueError, "input bytes differ"):
                compare_receipt(root, receipt, "feature tree", {"check": 1})


class ScopedPrefill(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.lock = self.root / "projection space" / "Cargo.lock"
        self.lock.parent.mkdir()
        self.lock.write_text("version = 4\n", encoding="utf-8")
        self.script = self.root / "scripts/ci/source-cache-cargo.sh"
        self.script.parent.mkdir(parents=True)

    def test_old_wrapper_cannot_widen_prefill(self):
        self.script.write_text("# old wrapper ignores arguments\n", encoding="utf-8")
        with patch("auth_reducer_workspace.subprocess.run") as run:
            self.assertFalse(prefill_projected_sources(self.root, self.lock))
            run.assert_not_called()

    def test_scope_passes_only_projected_lock(self):
        self.script.write_text("# usage: source-cache-cargo.sh [--lock NONEMPTY_LOCKFILE]\n", encoding="utf-8")
        with patch("auth_reducer_workspace.subprocess.run", return_value=subprocess.CompletedProcess([], 0)) as run:
            self.assertTrue(prefill_projected_sources(self.root, self.lock))
            run.assert_called_once_with(["timeout", "-k", "5s", "20s", "bash", str(self.script),
                                         "--lock", str(self.lock)], cwd=self.root, check=False)

    def test_prefill_failure_uses_normal_locked_cargo_and_missing_lock_fails(self):
        self.script.write_text("# usage: source-cache-cargo.sh [--lock NONEMPTY_LOCKFILE]\n", encoding="utf-8")
        with patch("auth_reducer_workspace.subprocess.run", return_value=subprocess.CompletedProcess([], 124)):
            self.assertFalse(prefill_projected_sources(self.root, self.lock))
        with patch("auth_reducer_workspace.subprocess.run", side_effect=OSError("timeout unavailable")):
            self.assertFalse(prefill_projected_sources(self.root, self.lock))
        with patch("auth_reducer_workspace.subprocess.run", return_value=subprocess.CompletedProcess([], 1)):
            self.assertFalse(prefill_projected_sources(self.root, self.lock))
        self.lock.unlink()
        with self.assertRaisesRegex(ValueError, "projected lock missing"):
            prefill_projected_sources(self.root, self.lock)


if __name__ == "__main__":
    unittest.main()
