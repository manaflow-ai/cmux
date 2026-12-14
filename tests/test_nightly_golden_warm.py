#!/usr/bin/env python3
"""Run the real golden shell entry point with disposable package and compiler fixtures."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-golden-compile.sh"


class GoldenWarmTest(unittest.TestCase):
    def run_golden(self, *, cache="shared", enabled=True, arm_exit=0,
                   arm_fetch=False, x86_exit=9, x86_log_blocked=False,
                   split=False, split_alias=False, split_cache_off=False,
                   split_clang_map_missing=False, repetitions=1):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            subprocess.run(["git", "init", "-q", str(root)], check=True)

            def write(path, content):
                p = root / path
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content)
                return p

            def executable(path, content):
                p = write(path, content)
                p.chmod(0o755)
                return p

            shutil.copyfile(SCRIPT, write("scripts/ci/nightly-golden-compile.sh", ""))
            lock = b"fixture lock"
            lockfile = "cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
            write(lockfile, lock.decode())
            key = hashlib.sha256(lock).hexdigest()[:16]
            write(f"volume/swiftpm-seed/{key}/SourcePackages/checkouts/fixture", "seeded")
            write("scripts/ci/swiftpm_prefetch_binary_artifacts.py", "pass\n")
            write("scripts/cmux-next/lib/nightly-swift-defines.sh", "CMUX_NIGHTLY_NEXT_SWIFT_DEFINES=''\n")
            write("scripts/cmux-next/lib/swift-size-opt.sh", "swift_size_opt_xcodebuild_args() { :; }\n")
            write("scripts/ci/lib/compile-output-cache.sh", 'cmux_compile_cache_run() { shift 5; "$@"; }\n')
            write("scripts/ci/fleet-compilation-cache.sh", """#!/bin/bash
echo SWIFT_ENABLE_PREFIX_MAPPING=YES
echo "SWIFT_OTHER_PREFIX_MAPPINGS=$CMUX_FLEET_CAS_DERIVED_DATA=/^dd"
if [[ "$CMUX_FLEET_CAS_DERIVED_DATA" != *.x86_64 || "$FIXTURE_SPLIT_CLANG_MAP_MISSING" != 1 ]]; then
    echo "CLANG_OTHER_PREFIX_MAPPINGS=$CMUX_FLEET_CAS_DERIVED_DATA=/^dd"
fi
if [[ "$CMUX_FLEET_CAS_DERIVED_DATA" == *.x86_64 && "$FIXTURE_SPLIT_CACHE_OFF" == 1 ]]; then exit 0; fi
if [[ "$FIXTURE_CACHE" == shared ]]; then
    echo COMPILATION_CACHE_ENABLE_PLUGIN=YES
    echo COMPILATION_CACHE_REMOTE_SERVICE_PATH=/fixture/socket
fi
""")
            # Emulate cp -cR on Linux; no real compiler, package network, or cache access.
            executable("bin/cp", """#!/bin/bash
if [[ "$1" == -cR ]]; then shift; exec /bin/cp -R "$@"; fi
exec /bin/cp "$@"
""")
            executable("scripts/ci/run-xcodebuild-with-diagnostics.sh", """#!/bin/bash
printf "fixture args: %s\n" "$*"
derived=""
packages=""
arch=""
previous=""
for arg in "$@"; do
    case "$previous" in
      -derivedDataPath) derived="$arg" ;;
      -clonedSourcePackagesDirPath) packages="$arg" ;;
    esac
    case "$arg" in ARCHS=*) arch="${arg#*=}" ;; esac
    previous="$arg"
done
if [[ -z "$derived" || -z "$packages" || -z "$arch" ]]; then exit 98; fi
mkdir -p "$derived/Build/Products" "$packages"
for marker in "$derived/Build/Products/fixture-owner" "$packages/fixture-owner"; do
    prior=none
    if [[ -f "$marker" ]]; then prior="$(cat "$marker")"; fi
    printf 'fixture prior owner: %s\\n' "$prior"
    printf '%s\\n' "$arch" > "$marker"
done
for arg in "$@"; do
    case "$arg" in
      ARCHS=arm64)
        echo arm64 >> "$FIXTURE_CALLS"
        echo '7/8 cacheable tasks'
        if [[ "$FIXTURE_ARM_FETCH" == 1 ]]; then echo 'Fetching from https://fixture.invalid/arm'; fi
        exit "$FIXTURE_ARM_EXIT"
        ;;
      ARCHS=x86_64)
        echo x86_64 >> "$FIXTURE_CALLS"
        echo '3/8 cacheable tasks'
        echo 'Fetching from https://fixture.invalid/x86'
        exit "$FIXTURE_X86_EXIT"
        ;;
    esac
done
exit 99
""")
            log = root / "golden.log"
            x86_log = root / "golden.log.x86_64"
            if x86_log_blocked:
                x86_log.mkdir()
            if split_alias:
                (root / "derived.x86_64").symlink_to(root / "derived", target_is_directory=True)
            calls = root / "calls"
            env = {
                **os.environ, "PATH": f"{root / 'bin'}:{os.environ['PATH']}",
                "HOME": str(root), "RUNNER_TEMP": str(root),
                "GITHUB_REF": "refs/heads/feat-cmux-next",
                "CMUX_GOLDEN_DERIVED_DATA": str(root / "derived"),
                "CMUX_SWIFTPM_SEED_DIR": str(root / "seeds"),
                "CMUX_TOOLCHAIN_STORE": str(root / "volume"),
                "CMUX_FLEET_CAS_ROOT": str(root / "no-socket"),
                "CMUX_GOLDEN_SKIP_SPM_SEED": "1", "CMUX_GOLDEN_ALLOW_PACKAGE_FETCH": "0",
                "CMUX_GOLDEN_X86_64": str(int(enabled)),
                "CMUX_GOLDEN_X86_SPLIT_DERIVED": str(int(split)),
                "FIXTURE_SPLIT_CACHE_OFF": str(int(split_cache_off)),
                "FIXTURE_SPLIT_CLANG_MAP_MISSING": str(int(split_clang_map_missing)),
                "CMUX_CI_DISABLE_COMPILATION_CACHE": "1" if cache == "disabled" else "0",
                "CMUX_CI_FLEET_CACHE_OFF": "0", "FIXTURE_CACHE": cache,
                "FIXTURE_CALLS": str(calls), "FIXTURE_ARM_EXIT": str(arm_exit),
                "FIXTURE_ARM_FETCH": str(int(arm_fetch)), "FIXTURE_X86_EXIT": str(x86_exit),
            }
            for _ in range(repetitions):
                result = subprocess.run(["bash", str(root / "scripts/ci/nightly-golden-compile.sh"), str(log)],
                                        cwd=root, env=env, capture_output=True, text=True, timeout=20)
            self.assertTrue(calls.exists(), result.stdout + result.stderr)
            return (result, calls.read_text().splitlines(), log.read_text(),
                    x86_log.read_text() if x86_log.is_file() else "")

    def test_optional_failure_and_fetch_leave_arm_receipt_and_verdict_intact(self):
        result, calls, log, optional = self.run_golden()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64", "x86_64"])
        self.assertIn("golden swiftpm: seed hit", result.stdout)
        self.assertIn("golden compile cache: 7/8 cacheable tasks", log)
        self.assertNotIn("3/8 cacheable tasks", log)
        self.assertNotIn("Fetching", log)
        self.assertIn("3/8 cacheable tasks", optional)
        self.assertIn("golden x86_64 warm: exit 9", optional)

    def test_optional_warming_skips_when_disabled_or_shared_cache_absent(self):
        for cache, enabled in (("local", True), ("disabled", True), ("shared", False)):
            with self.subTest(cache=cache, enabled=enabled):
                result, calls, log, optional = self.run_golden(cache=cache, enabled=enabled)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64"])
                self.assertFalse(optional)
                self.assertIn("golden x86_64 warm: skipped", result.stdout)

    def test_required_compile_failure_and_seed_fetch_are_still_failures(self):
        for arm_exit, arm_fetch, expected in ((5, False, 5), (0, True, 1)):
            with self.subTest(arm_exit=arm_exit, arm_fetch=arm_fetch):
                result, calls, log, optional = self.run_golden(arm_exit=arm_exit, arm_fetch=arm_fetch)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64"])
                self.assertFalse(optional)

    def test_unwritable_optional_log_skips_the_optional_compile(self):
        result, calls, _, optional = self.run_golden(x86_log_blocked=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64"])
        self.assertFalse(optional)

    def test_split_state_uses_distinct_paths_and_remapped_cache(self):
        result, calls, primary, optional = self.run_golden(split=True, x86_exit=0)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, ["arm64", "x86_64"])
        self.assertIn("golden x86_64 warm layout: isolated", result.stdout)
        self.assertIn("derived.x86_64 -destination", optional)
        self.assertIn("derived.x86_64/SourcePackages -packageCachePath", optional)
        self.assertIn("derived.x86_64=/^dd", optional)
        self.assertNotIn("derived.x86_64", primary)

    def test_split_refuses_alias_and_lost_shared_cache(self):
        for extra in ({"split_alias": True}, {"split_cache_off": True},
                      {"split_clang_map_missing": True}):
            with self.subTest(extra=extra):
                result, calls, _, _ = self.run_golden(split=True, **extra)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64"])
                self.assertIn("golden x86_64 warm: skipped", result.stdout)

    def test_repeated_builds_preserve_each_architecture_state(self):
        for split in (False, True):
            with self.subTest(split=split):
                result, calls, primary, optional = self.run_golden(
                    split=split, x86_exit=0, repetitions=2)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(calls, ["arm64", "x86_64", "arm64", "x86_64"])
                arm_prior = "arm64" if split else "x86_64"
                x86_prior = "x86_64" if split else "arm64"
                self.assertEqual(primary.count(f"fixture prior owner: {arm_prior}\n"), 2)
                self.assertEqual(optional.count(f"fixture prior owner: {x86_prior}\n"), 2)


if __name__ == "__main__":
    unittest.main()
