#!/usr/bin/env python3
"""Guards for cross-channel compiler cache and build-flag unification across scripts/."""
from __future__ import annotations

from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class BuildScriptCacheUnificationTests(unittest.TestCase):
    def test_reloads_sh_uses_swift_size_opt_and_scrubs_xcodebuild_env(self) -> None:
        text = (ROOT / "scripts/reloads.sh").read_text(encoding="utf-8")
        self.assertIn("cmux-next/lib/swift-size-opt.sh", text)
        self.assertIn("swift_size_opt_xcodebuild_args", text)
        self.assertIn("xcodebuild_env.py", text)
        self.assertIn("scrub_xcodebuild_env", text)

    def test_swap_binary_sh_uses_unified_cas_prefix_mapping_and_batch_guard(self) -> None:
        text = (ROOT / "scripts/cmux-next/swap-binary.sh").read_text(encoding="utf-8")
        self.assertIn("scripts/ci/fleet-compilation-cache.sh", text)
        self.assertIn("CMUX_FLEET_CAS_REPO_ROOT=", text)
        self.assertIn("CMUX_FLEET_CAS_DERIVED_DATA=", text)
        self.assertIn("cmux_next_cas_settings", text)
        self.assertIn("cmux_next_cas_limit_bytes", text)

    def test_check_release_compile_applies_size_opt_for_all_release_modes(self) -> None:
        text = (ROOT / "scripts/cmux-next/check-release-compile.sh").read_text(encoding="utf-8")
        self.assertIn(
            'if [[ "$configuration" == Release && -f "$(dirname "${BASH_SOURCE[0]}")/lib/swift-size-opt.sh" ]]',
            text,
        )
        self.assertIn("swift_size_opt_xcodebuild_args", text)

    def test_rust_cache_env_yields_to_cargo_build_rustc_wrapper_and_unifies_incremental(self) -> None:
        lib = ROOT / "scripts/cmux-next/lib/rust-cache-env.sh"
        probe = (
            f'source "{lib}"; cmux_next_rust_cache_env; '
            'printf "W=%s\\nCW=%s\\nI=%s\\nDI=%s\\nRI=%s\\nTI=%s\\nBI=%s\\n" '
            '"${RUSTC_WRAPPER:-}" "${CARGO_BUILD_RUSTC_WRAPPER:-}" "${CARGO_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_DEV_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_RELEASE_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_TEST_INCREMENTAL:-}" '
            '"${CARGO_PROFILE_BENCH_INCREMENTAL:-}"'
        )
        base = {
            "PATH": "/usr/bin:/bin",
            "CARGO_PROFILE_DEV_INCREMENTAL": "true",
            "CARGO_PROFILE_RELEASE_INCREMENTAL": "true",
            "CARGO_PROFILE_TEST_INCREMENTAL": "true",
            "CARGO_PROFILE_BENCH_INCREMENTAL": "true",
        }
        out_cache = subprocess.check_output(
            ["bash", "-euo", "pipefail", "-c", probe],
            env={**base, "CARGO_BUILD_RUSTC_WRAPPER": "/opt/kache/kache"},
            text=True,
        )
        got = dict(line.split("=", 1) for line in out_cache.splitlines())
        self.assertEqual(got["W"], "")
        self.assertEqual(got["CW"], "/opt/kache/kache")
        self.assertEqual(got["I"], "0")
        self.assertEqual(got["DI"], "false")
        self.assertEqual(got["RI"], "false")
        self.assertEqual(got["TI"], "false")
        self.assertEqual(got["BI"], "false")

        out_non_cache = subprocess.check_output(
            ["bash", "-euo", "pipefail", "-c", probe],
            env={**base, "CARGO_BUILD_RUSTC_WRAPPER": "/custom/rustc-parallel-acpmux.sh"},
            text=True,
        )
        got_nc = dict(line.split("=", 1) for line in out_non_cache.splitlines())
        self.assertEqual(got_nc["DI"], "true")
        self.assertEqual(got_nc["RI"], "true")

    def test_diff_sidecar_and_ffi_scripts_guard_optional_rust_cache_env_helper(self) -> None:
        """Standalone build scripts must source rust-cache-env.sh guarded on file existence
        so isolated test fixtures without scripts/cmux-next/lib keep working."""
        for rel in (
            "scripts/build-diff-sidecar.sh",
            "scripts/cmux-next/build-layout-reducer-ffi.sh",
            "scripts/cmux-next/build-rd-ffi.sh",
            "scripts/cmux-next/build-cmux-remote-dev.sh",
            "scripts/cmux-next/build-action-catalog-linux.sh",
            "scripts/ios-ffi-bindings.sh",
        ):
            with self.subTest(script=rel):
                text = (ROOT / rel).read_text(encoding="utf-8")
                self.assertIn("lib/rust-cache-env.sh", text)
                self.assertIn("cmux_next_rust_cache_env", text)
                self.assertIn("if [[ -f", text)


if __name__ == "__main__":
    unittest.main()
