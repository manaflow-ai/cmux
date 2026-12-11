#!/usr/bin/env python3
"""Auth workspace projection keeps only the original lock's exact closure."""
from copy import deepcopy
from pathlib import Path
import sys
import tomllib
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from auth_reducer_workspace import closure, projected_lock, projected_manifest, validate_resolution  # noqa: E402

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


if __name__ == "__main__":
    unittest.main()
