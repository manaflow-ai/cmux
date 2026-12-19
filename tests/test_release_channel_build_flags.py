#!/usr/bin/env python3
"""Guard Swift Release compile-flag parity across Nightly, RC, Stable, and Golden."""
from __future__ import annotations

import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
RELEASE_FLAGS_LIB = ROOT / "scripts/cmux-next/lib/release-swift-flags.sh"
SIZE_OPT_LIB = ROOT / "scripts/cmux-next/lib/swift-size-opt.sh"
NIGHTLY_DEFINES_LIB = ROOT / "scripts/cmux-next/lib/nightly-swift-defines.sh"
BLOCKING_TABLE = ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextCompat/Threading/BlockingViolationTable.swift"
RELEASE_YML = ROOT / ".github/workflows/release.yml"
NIGHTLY_BUILD = ROOT / "scripts/ci/nightly-steps/app-build-release.sh"
GOLDEN_BUILD = ROOT / "scripts/ci/nightly-golden-compile.sh"


def run_bash(script: str, cwd: Path = ROOT, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    merged = dict(os.environ)
    if env:
        merged.update(env)
    return subprocess.run(["/bin/bash", "-euo", "pipefail", "-c", script], cwd=cwd, env=merged, text=True, capture_output=True)


class ReleaseChannelBuildFlagsTests(unittest.TestCase):
    def test_release_swift_flags_lib_matches_nightly_size_opt_and_defines(self) -> None:
        size_opt = run_bash(f"source {shlex.quote(str(SIZE_OPT_LIB))}; swift_size_opt_xcodebuild_args")
        self.assertEqual(size_opt.returncode, 0, size_opt.stderr)
        expected_size_lines = [line for line in size_opt.stdout.splitlines() if line]
        self.assertGreater(len(expected_size_lines), 10)

        defines = run_bash(f'source {shlex.quote(str(NIGHTLY_DEFINES_LIB))}; printf "%s" "$CMUX_NIGHTLY_NEXT_SWIFT_DEFINES"')
        self.assertEqual(defines.returncode, 0, defines.stderr)
        self.assertEqual(defines.stdout.strip(), "-DCMUX_BLOCKING_CHECKS")

        unified = run_bash(f"source {shlex.quote(str(RELEASE_FLAGS_LIB))}; cmux_release_swift_xcodebuild_args {shlex.quote(str(ROOT))}")
        self.assertEqual(unified.returncode, 0, unified.stderr)
        got = [line for line in unified.stdout.splitlines() if line]

        expected = expected_size_lines + [
            "OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_BLOCKING_CHECKS",
            "COMPILER_INDEX_STORE_ENABLE=NO",
        ]
        self.assertEqual(got, expected)

    def test_release_swift_flags_omits_blocking_define_without_runtime_gate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp)
            (fake / "scripts/cmux-next/lib").mkdir(parents=True)
            for src in (RELEASE_FLAGS_LIB, SIZE_OPT_LIB, NIGHTLY_DEFINES_LIB):
                shutil.copy2(src, fake / "scripts/cmux-next/lib" / src.name)
            fake_lib = shlex.quote(str(fake / "scripts/cmux-next/lib/release-swift-flags.sh"))
            res = run_bash(
                f"source {fake_lib}; cmux_release_swift_xcodebuild_args {shlex.quote(str(fake))}",
                cwd=fake,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            lines = [line for line in res.stdout.splitlines() if line]
            self.assertIn("SWIFT_OPTIMIZATION_LEVEL=$(CMUX_SWIFT_OPT_$(TARGET_NAME):default=-Osize)", lines)
            self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", lines)
            self.assertFalse(any("CMUX_BLOCKING_CHECKS" in line for line in lines), lines)

    def test_blocking_violation_table_runtime_gates_rc_and_stable_quiet(self) -> None:
        src = BLOCKING_TABLE.read_text(encoding="utf-8")
        self.assertIn("static func isEnabledForReleaseChecks(bundleID: String?) -> Bool", src)
        self.assertIn("if identity.kind == .rc || identity.kind == .release { return false }", src)
        self.assertIn("if let bundleID, BuildIdentity.stableBundleIDs.contains(bundleID) { return false }", src)

    def test_release_workflow_both_compile_jobs_use_unified_release_swift_flags(self) -> None:
        doc = yaml.safe_load(RELEASE_YML.read_text(encoding="utf-8"))
        for job_name in ("build-universal", "build-sign-notarize"):
            steps = doc["jobs"][job_name]["steps"]
            build_step = next(s for s in steps if s.get("name") == "Build app (Release)")
            script = build_step["run"]
            for needle in (
                "scripts/cmux-next/lib/release-swift-flags.sh",
                "cmux_release_swift_xcodebuild_args",
                "scripts/ci/fleet-compilation-cache.sh",
                'CMUX_FLEET_CAS_REPO_ROOT="$PWD"',
                'CMUX_FLEET_CAS_DERIVED_DATA="$derived_data"',
                '-packageCachePath "$PWD/.spm-cache/.package-cache"',
                'COMPILATION_CACHE_LIMIT_SIZE="$cas_limit_bytes"',
                "swiftpm_seed_package_cache",
            ):
                self.assertIn(needle, script, f"{job_name} missing {needle}")

    def test_nightly_and_golden_align_on_size_opt_and_blocking_define(self) -> None:
        nightly_src = NIGHTLY_BUILD.read_text(encoding="utf-8")
        self.assertIn("swift-size-opt.sh", nightly_src)
        self.assertIn("nightly-swift-defines.sh", nightly_src)
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", nightly_src)

        golden_src = GOLDEN_BUILD.read_text(encoding="utf-8")
        self.assertIn("swift-size-opt.sh", golden_src)
        self.assertIn("nightly-swift-defines.sh", golden_src)
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", golden_src)


if __name__ == "__main__":
    unittest.main()
