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
    "cmux-tui/crates/cmux-remote-browser-host/Cargo.toml",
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

    def test_dependency_glob_that_turns_debug_off_keeps_host_dylibs_unstripped(self):
        # A [profile.X.package."*"] override outranks [profile.X.build-override], and an
        # explicit debug = false there makes cargo resolve strip = "debuginfo" for every
        # external proc-macro and build script. macOS 27 dyld refuses those dylibs
        # (rust-lang/rust#157750), so rustc reports E0463 can't find crate for the macro:
        # the app FFI release after #87533. The glob must say strip = false itself.
        for rel in STANDALONE_WORKSPACES + ("cmux-tui/Cargo.toml",):
            data = tomllib.loads((ROOT / rel).read_text(encoding="utf-8"))
            for name, profile in data["profile"].items():
                glob = profile.get("package", {}).get("*", {})
                if "debug" in glob:
                    with self.subTest(workspace=rel, profile=name):
                        self.assertIs(glob.get("strip"), False)

    def test_check_cmux_scheme_compile_release_uses_swift_size_opt(self):
        script = (ROOT / "scripts/cmux-next/check-cmux-scheme-compile.sh").read_text(encoding="utf-8")
        self.assertIn("scripts/cmux-next/lib/swift-size-opt.sh", script)
        self.assertIn("swift_size_opt_xcodebuild_args", script)


    def test_remote_browser_host_release_profile_optimizes_for_size(self):
        data = tomllib.loads(
            (ROOT / "cmux-tui/crates/cmux-remote-browser-host/Cargo.toml").read_text(encoding="utf-8")
        )
        release = data["profile"]["release"]
        self.assertEqual(release.get("opt-level"), "z")
        self.assertEqual(release.get("lto"), "fat")
        self.assertEqual(release.get("codegen-units"), 1)
        self.assertNotEqual(release.get("panic"), "abort")
        self.assertIs(release["build-override"].get("strip"), False)


if __name__ == "__main__":
    unittest.main()
