#!/usr/bin/env python3
"""Unit tests for narrowed iOS Rust routing (ios_rust_route.py) and fast pair-skew profile defaults."""
from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ios_rust_route  # noqa: E402
import pr_router  # noqa: E402


class IosRustRouteNarrowTest(unittest.TestCase):
    def test_joined_workspace_routes_only_phone_closure_not_unrelated_cmux_tui_members(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = {
                "cmux-tui/Cargo.toml": (
                    '[workspace]\n'
                    'members = ["crates/shared", "crates/unrelated", "../cmux-next-ios/rust", "../cmux-next-ios/rust/crates/phone"]\n'
                    '[workspace.dependencies]\n'
                    'shared = { path = "crates/shared" }\n'
                    '[patch.crates-io]\n'
                    'smoltcp = { path = "vendor/smoltcp" }\n'
                ),
                "cmux-tui/Cargo.lock": "",
                "cmux-tui/rust-toolchain.toml": "channel = 'stable'\n",
                "cmux-tui/crates/shared/Cargo.toml": (
                    '[package]\nname = "shared"\nversion = "0.1.0"\nedition = "2021"\n'
                    '[dependencies]\nsmoltcp = "0.14"\n'
                ),
                "cmux-tui/crates/unrelated/Cargo.toml": (
                    '[package]\nname = "unrelated"\nversion = "0.1.0"\nedition = "2021"\n'
                ),
                "cmux-tui/vendor/smoltcp/Cargo.toml": (
                    '[package]\nname = "smoltcp"\nversion = "0.14.0"\nedition = "2021"\n'
                ),
                "cmux-next-ios/rust/Cargo.toml": (
                    '[package]\nname = "phone-anchor"\nversion = "0.1.0"\nworkspace = "../../cmux-tui"\n'
                ),
                "cmux-next-ios/rust/crates/phone/Cargo.toml": (
                    '[package]\nname = "phone"\nversion = "0.1.0"\nworkspace = "../../../../cmux-tui"\n'
                    '[dependencies]\nshared.workspace = true\n'
                ),
            }
            for rel, content in files.items():
                fp = root / rel
                fp.parent.mkdir(parents=True, exist_ok=True)
                fp.write_text(content, encoding="utf-8")

            got = ios_rust_route.crates(root=root)
            self.assertEqual(
                got,
                [
                    "cmux-next-ios/rust/crates/phone",
                    "cmux-tui/crates/shared",
                    "cmux-tui/vendor/smoltcp",
                ],
            )
            self.assertNotIn("cmux-tui/crates/unrelated", got)

    @unittest.skipUnless((ROOT / "cmux-next-ios/rust/Cargo.toml").is_file(), "cmux checkout absent")
    def test_manifest_matches_generator_and_excludes_unrelated_desktop_crates(self) -> None:
        self.assertEqual(ios_rust_route.diff(manifest=ROOT / "scripts/ci/pr_router.json", root=ROOT), {})
        cfg = pr_router.load_manifest()["ios-link-ffi-linux.yml"]
        for unrelated in (
            "cmux-tui/crates/acpmux/src/hub/steer_end.rs",
            "cmux-tui/crates/cmux-customize/src/library.rs",
            "cmux-tui/crates/cmux-tui/src/main.rs",
        ):
            self.assertFalse(pr_router.matches_filter(cfg, [unrelated]), unrelated)
            self.assertFalse(pr_router.affects(cfg, [unrelated]), unrelated)
        for linked in (
            "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/lib.rs",
            "cmux-tui/crates/cmux-wg/src/lib.rs",
            "cmux-tui/vendor/smoltcp/src/lib.rs",
        ):
            self.assertTrue(pr_router.matches_filter(cfg, [linked]), linked)
            self.assertTrue(pr_router.affects(cfg, [linked]), linked)

    @unittest.skipUnless(
        (ROOT / "cmux-next-ios/rust/Cargo.toml").is_file() and shutil.which("cargo") is not None,
        "cmux checkout or cargo absent",
    )
    def test_generator_matches_cargo_metadata_exactly(self) -> None:
        proc = subprocess.run(
            ["cargo", "metadata", "--offline", "--manifest-path", str(ROOT / "cmux-next-ios/rust/Cargo.toml"), "--format-version", "1"],
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            self.skipTest(f"offline cargo metadata unavailable: {proc.stderr.strip()[:120]}")
        meta = json.loads(proc.stdout)
        expected = set()
        for pkg in meta["packages"]:
            mp = Path(pkg["manifest_path"]).resolve()
            try:
                expected.add(str(mp.parent.relative_to(ROOT.resolve())))
            except ValueError:
                continue
        self.assertEqual(set(ios_rust_route.crates(root=ROOT)), expected)


class MobilePairSkewProfileTest(unittest.TestCase):
    def test_pair_skew_defaults_to_dev_profile_without_debuginfo(self) -> None:
        script = (ROOT / "scripts/ci/mobile-pair-skew.sh").read_text(encoding="utf-8")
        self.assertIn('profile="${PAIR_SKEW_PROFILE:-dev}"', script)
        self.assertIn('CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}"', script)
        self.assertIn("--profile \"$profile\"", script)
        self.assertNotIn("cargo build --release", script)


if __name__ == "__main__":
    unittest.main()
