#!/usr/bin/env python3
"""Hermetic tests for cmux-next-ios-sim.sh Xcode compilation cache and APFS CoW SourcePackages seeding."""

from __future__ import annotations

import os
import platform
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"
FLEET_CACHE = ROOT / "scripts/ci/fleet-compilation-cache.sh"


def extract_function(source: str, name: str) -> str:
    start = source.index(f"{name}() {{")
    end = source.index("\n}\n", start) + 3
    return source[start:end]


class IosSimCompilationCacheTests(unittest.TestCase):
    def setUp(self) -> None:
        self.text = SCRIPT.read_text(encoding="utf-8")

    def test_bash_syntax_valid(self) -> None:
        res = subprocess.run(["bash", "-n", str(SCRIPT)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_all_simulator_build_sites_wire_compilation_cache_and_cow_seeding(self) -> None:
        self.assertIn('ios_sim_seed_source_packages "$1"', self.text)
        self.assertIn('ios_sim_seed_source_packages "$dd_root/dd-device"', self.text)
        self.assertIn('ios_sim_seed_source_packages "$dd_root/dd-base"', self.text)
        self.assertIn('ios_sim_seed_source_packages "$dd_root/dd-test"', self.text)
        self.assertIn('ios_sim_compilation_cache_settings "$dd"', self.text)
        self.assertIn('ios_sim_compilation_cache_settings "$dd_root/dd-ui"', self.text)
        self.assertIn('ios_sim_compilation_cache_settings "$dd_root/dd-test"', self.text)
        self.assertIn('ios_sim_compilation_cache_settings "$dd_root/dd-base" "$base_src"', self.text)
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", self.text)

    def test_cache_settings_helper_default_and_overrides(self) -> None:
        fn = extract_function(self.text, "ios_sim_compilation_cache_settings")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            (root / "scripts/ci").mkdir(parents=True)
            shutil.copy2(FLEET_CACHE, root / "scripts/ci/fleet-compilation-cache.sh")
            dd = root / ".build/ios-sim-dd/dd"
            base_src = Path(tmp) / "base-src"
            base_src.mkdir()

            def run_helper(target_dd: Path, repo_override: Path | None = None, **extra_env: str) -> list[str]:
                env = {**os.environ, "CMUX_FLEET_CAS_ROOT": "/nonexistent", **extra_env}
                env.pop("CMUX_CI_DISABLE_COMPILATION_CACHE", None)
                env.pop("CMUX_CI_FLEET_CACHE_OFF", None)
                call = f'ios_sim_compilation_cache_settings "{target_dd}"'
                if repo_override is not None:
                    call += f' "{repo_override}"'
                cmd = f'set -euo pipefail; root="{root}"; {fn}\n{call}\nprintf "%s\\n" "${{sim_cache_settings[@]}}" '
                res = subprocess.run(["bash", "-c", cmd], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
                self.assertEqual(res.returncode, 0, res.stderr)
                return [line for line in res.stdout.splitlines() if line]

            default_args = run_helper(dd)
            self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", default_args)
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", default_args)
            self.assertIn("COMPILATION_CACHE_LIMIT_SIZE=3221225472", default_args)
            self.assertIn("SWIFT_ENABLE_PREFIX_MAPPING=YES", default_args)
            self.assertIn("CLANG_ENABLE_PREFIX_MAPPING=YES", default_args)
            self.assertIn(f"COMPILATION_CACHE_CAS_PATH={root}/.build/compilation-cache", default_args)
            if " " not in str(root):
                self.assertIn(f"SWIFT_OTHER_PREFIX_MAPPINGS={root}=/^repo {dd}=/^dd", default_args)

            base_args = run_helper(root / ".build/ios-sim-dd/dd-base", repo_override=base_src)
            if " " not in str(base_src) and " " not in str(root):
                self.assertIn(
                    f"SWIFT_OTHER_PREFIX_MAPPINGS={base_src}=/^repo {root}/.build/ios-sim-dd/dd-base=/^dd",
                    base_args,
                )

            disabled_cache = run_helper(dd, CMUX_IOS_SIM_COMPILATION_CACHE="0")
            self.assertEqual(disabled_cache, ["COMPILER_INDEX_STORE_ENABLE=NO"])

            index_on = run_helper(dd, CMUX_IOS_SIM_INDEX_STORE="1")
            self.assertNotIn("COMPILER_INDEX_STORE_ENABLE=NO", index_on)
            self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", index_on)

    def test_kit_test_build_keeps_real_source_paths(self) -> None:
        # Kit tests read the package's sources through #filePath; a project prefix map turns it into /^src/...
        # (step d78055fe, 2026-12-15). The kit build keeps the cache but no map that rewrites its own paths.
        self.assertIn('ios_sim_compilation_cache_settings "$dd_root/dd-test"\n  ios_sim_keep_source_paths\n', self.text)
        fn = extract_function(self.text, "ios_sim_keep_source_paths")

        def run(settings: list[str]) -> list[str]:
            quoted = " ".join("'" + x + "'" for x in settings)
            cmd = (f"set -euo pipefail; sim_cache_settings=({quoted})\n{fn}\nios_sim_keep_source_paths\n"
                   "printf '%s\\n' \"${sim_cache_settings[@]}\"")
            res = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(res.returncode, 0, res.stderr)
            return res.stdout.splitlines()

        self.assertEqual(run([
            "COMPILER_INDEX_STORE_ENABLE=NO", "COMPILATION_CACHE_ENABLE_CACHING=YES",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES", "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES", "SWIFT_OTHER_PREFIX_MAPPINGS=/r=/^repo /d=/^dd",
            "CLANG_OTHER_PREFIX_MAPPINGS=/r=/^repo /d=/^dd", "COMPILATION_CACHE_CAS_PATH=/c/cas",
        ]), [
            "COMPILER_INDEX_STORE_ENABLE=NO", "COMPILATION_CACHE_ENABLE_CACHING=YES",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES", "COMPILATION_CACHE_CAS_PATH=/c/cas",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=NO", "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=NO",
        ])
        self.assertEqual(run([]), ["SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=NO", "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=NO"])

    @unittest.skipUnless(platform.system() == "Darwin", "APFS CoW cp -cR is macOS-specific")
    def test_apfs_cow_source_packages_seeding(self) -> None:
        fn = extract_function(self.text, "ios_sim_seed_source_packages")
        with tempfile.TemporaryDirectory() as tmp:
            dd_root = Path(tmp) / "ios-sim-dd"
            donor_repo = dd_root / "dd/SourcePackages/repositories/pkg.git"
            donor_repo.mkdir(parents=True)
            (donor_repo / "HEAD").write_text("ref: refs/heads/main\n", encoding="utf-8")
            (dd_root / "dd/SourcePackages/workspace-state.json").write_text("{}", encoding="utf-8")
            summary = Path(tmp) / "SUMMARY.md"

            def run_seed(target_name: str, **extra_env: str) -> str:
                target = dd_root / target_name
                cmd = (
                    f'set -euo pipefail; dd_root="{dd_root}"; '
                    f'note() {{ printf "%s\\n" "$*" >> "{summary}"; }}; '
                    f'{fn}\nios_sim_seed_source_packages "{target}"'
                )
                res = subprocess.run(
                    ["bash", "-c", cmd],
                    env={**os.environ, **extra_env},
                    capture_output=True,
                    text=True, stdin=subprocess.DEVNULL,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                return summary.read_text(encoding="utf-8") if summary.exists() else ""

            # Opt-out leaves target untouched.
            run_seed("dd-ui", CMUX_IOS_SIM_COW_SEED_SPM="0")
            self.assertFalse((dd_root / "dd-ui/SourcePackages").exists())

            # Default seeds cold dd-ui from populated dd.
            notes = run_seed("dd-ui")
            self.assertTrue((dd_root / "dd-ui/SourcePackages/repositories/pkg.git/HEAD").is_file())
            self.assertIn("APFS CoW-seeded dd-ui from dd", notes)
            self.assertEqual(list((dd_root / "dd-ui").glob(".SourcePackages.seed.*")), [])

            # Already-populated target is not overwritten.
            (dd_root / "dd-ui/SourcePackages/marker.txt").write_text("keep", encoding="utf-8")
            before_len = len(summary.read_text(encoding="utf-8"))
            run_seed("dd-ui")
            self.assertEqual((dd_root / "dd-ui/SourcePackages/marker.txt").read_text(encoding="utf-8"), "keep")
            self.assertEqual(len(summary.read_text(encoding="utf-8")), before_len)


    def test_prebuilt_ui_products_skips_compilation_cache_and_helpers_are_defined_outside_build_block(self) -> None:
        # Regression (step 38898c1b0623): products=<ui-build-job> skips `if [[ -z "$ui_products_job" ]]; then`, so
        # defining ios_sim_compilation_cache_settings inside that block caused exit 127 (`command not found`) on every
        # prebuilt simulator shard. Helpers must be hoisted above that block, and the ui_xctestrun branch must skip
        # calling ios_sim_compilation_cache_settings entirely.
        build_if = self.text.index('if [[ -z "$ui_products_job" ]]; then  # compile only if products were not supplied')
        for helper in (
            "ios_sim_seed_source_packages() {",
            "ios_sim_compilation_cache_settings() {",
            "ios_sim_keep_source_paths() {",
            "ios_sim_dd_guard() {",
        ):
            self.assertLess(self.text.index(helper), build_if, f"{helper} must be defined before ui_products_job gate")

        ui_start = self.text.index('  ui_status=0\n  if [[ -n "$ui_xctestrun" ]]; then')
        ui_end = self.text.index('  if [[ $ui_profile -eq 0 && ${#ui_cold[@]} -gt 0 ]]; then', ui_start)
        ui_setup = self.text[ui_start:ui_end]
        # Execute the extracted UI setup block with ui_xctestrun set and NO ios_sim_compilation_cache_settings defined.
        probe = (
            'set -euo pipefail\n'
            'ui_xctestrun=/tmp/fake.xctestrun\n'
            'ui_udid=SIM-123\n'
            'ui_config=Demo\n'
            'ui_prebuild_status=0\n'
            'unset dd_root\n'
            + ui_setup
            + 'printf "action=%s\n" "$ui_action"\n'
            + 'printf "argv=%s\n" "${ui_xcodebuild[*]}"\n'
        )
        res = subprocess.run(["bash", "-c", probe], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("action=test-without-building", res.stdout)
        self.assertIn("argv=-xctestrun /tmp/fake.xctestrun -destination id=SIM-123,arch=arm64 -quiet", res.stdout)

if __name__ == "__main__":
    unittest.main()
