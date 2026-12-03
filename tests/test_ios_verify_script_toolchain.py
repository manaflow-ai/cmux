#!/usr/bin/env python3
"""A flows.json cargo script runs on the toolchain its crate pins: rustup reads rust-toolchain.toml only from the
working directory, so `cargo check --manifest-path cmux-next-ios/rust/Cargo.toml` from the repo root failed on a
host with no rustup default ("no default is configured", cmux#69693's proof, 2026-11-30)."""
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

REPO = Path(__file__).resolve().parents[1]


class ScriptToolchain(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="ios-verify-tc-"))
        (self.root / "ios" / "rust" / "crates").mkdir(parents=True)
        (self.root / "ios" / "rust" / "rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n')

    def test_reads_the_manifest_dirs_pin(self):
        argv = ["cargo", "check", "--manifest-path", "ios/rust/Cargo.toml", "-p", "x"]
        self.assertEqual(ios_verify.manifest_toolchain(argv, self.root), "1.95.0")
        argv = ["cargo", "check", "--manifest-path=ios/rust/crates/Cargo.toml"]
        self.assertEqual(ios_verify.manifest_toolchain(argv, self.root), "1.95.0")

    def test_none_without_cargo_manifest_or_pin(self):
        self.assertIsNone(ios_verify.manifest_toolchain(["bash", "x.sh"], self.root))
        self.assertIsNone(ios_verify.manifest_toolchain(["cargo", "check"], self.root))
        (self.root / "other").mkdir()
        self.assertIsNone(ios_verify.manifest_toolchain(["cargo", "check", "--manifest-path", "other/Cargo.toml"],
                                                        self.root))

    def test_legacy_plain_file(self):
        (self.root / "ios" / "rust" / "rust-toolchain.toml").unlink()
        (self.root / "ios" / "rust" / "rust-toolchain").write_text("stable\n")
        self.assertEqual(ios_verify.manifest_toolchain(["cargo", "b", "--manifest-path", "ios/rust/Cargo.toml"],
                                                       self.root), "stable")

    def test_run_script_sets_rustup_toolchain_unless_set(self):
        seen = {}

        def fake_run(argv, **kw):
            seen["env"] = kw.get("env")
            return ios_verify.subprocess.CompletedProcess(argv, 0, "", "")
        with mock.patch.object(ios_verify, "SCRIPTS_AT", self.root), \
                mock.patch.object(ios_verify.subprocess, "run", fake_run), \
                mock.patch.dict(os.environ, {"GH_TOKEN": "secret"}, clear=False):
            os.environ.pop("RUSTUP_TOOLCHAIN", None)
            r = ios_verify.run_script("cargo check --manifest-path ios/rust/Cargo.toml -p x")
            self.assertEqual(r["result"], "pass")
            self.assertEqual(seen["env"]["RUSTUP_TOOLCHAIN"], "1.95.0")
            self.assertNotIn("GH_TOKEN", seen["env"])  # the token scrub still holds
            os.environ["RUSTUP_TOOLCHAIN"] = "nightly"
            ios_verify.run_script("cargo check --manifest-path ios/rust/Cargo.toml -p x")
            self.assertEqual(seen["env"]["RUSTUP_TOOLCHAIN"], "nightly")

    def test_every_flows_cargo_script_resolves_a_pin(self):
        """Detector: each cargo --manifest-path script flows.json lists finds its crate's pin in this repo."""
        import json
        flows = json.loads((REPO / "cmux-next-ios" / "FlowSuite" / "flows.json").read_text())
        scripts = []

        def walk(o):
            if isinstance(o, dict):
                for k, v in o.items():
                    if k == "scripts" and isinstance(v, list):
                        scripts.extend(x for x in v if isinstance(x, str))
                    else:
                        walk(v)
            elif isinstance(o, list):
                for v in o:
                    walk(v)
        walk(flows)
        cargo = [s for s in scripts if s.startswith("cargo ") and "--manifest-path" in s]
        self.assertTrue(cargo)
        for s in cargo:
            self.assertTrue(ios_verify.manifest_toolchain(ios_verify.shlex.split(s), REPO), s)


if __name__ == "__main__":
    unittest.main()
