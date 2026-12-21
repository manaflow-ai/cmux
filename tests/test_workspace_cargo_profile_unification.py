#!/usr/bin/env python3
"""Guard cross-channel kache/sccache profile unification across standalone Rust workspaces
and Release size-opt parity in check-cmux-scheme-compile.sh."""
from pathlib import Path
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]

STANDALONE_WORKSPACES = (
    "Native/OptChat/optchat-chief/Cargo.toml",
    "cmux-next-ios/rust/Cargo.toml",
    "cmux-tui/crates/cmux-app-ffi/Cargo.toml",
    "cmux-tui/crates/cmux-rd-host/Cargo.toml",
    "Native/DiffSidecar/Cargo.toml",
    "first-party-apps/cloud/server/Cargo.toml",
    "cmux-tui/relays/cloudflare-do/Cargo.toml",
    "services/iroh-relay-minter/Cargo.toml",
)


class StandaloneWorkspaceProfileUnificationTest(unittest.TestCase):
    def test_standalone_workspaces_unify_external_dep_debuginfo_and_dev_cgu(self):
        for rel in STANDALONE_WORKSPACES:
            with self.subTest(workspace=rel):
                data = tomllib.loads((ROOT / rel).read_text(encoding="utf-8"))
                profiles = data["profile"]
                self.assertIs(profiles["release"]["package"]["*"].get("debug"), False)
                self.assertEqual(profiles["dev"]["package"]["*"].get("codegen-units"), 16)

    def test_check_cmux_scheme_compile_release_uses_swift_size_opt(self):
        script = (ROOT / "scripts/cmux-next/check-cmux-scheme-compile.sh").read_text(encoding="utf-8")
        self.assertIn("scripts/cmux-next/lib/swift-size-opt.sh", script)
        self.assertIn("swift_size_opt_xcodebuild_args", script)


if __name__ == "__main__":
    unittest.main()
