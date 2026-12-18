#!/usr/bin/env python3
"""Tests for warm, cross-channel incremental universal Release builds (release.yml build-universal)."""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/build-universal-release.sh"
WORKFLOW = ROOT / ".github/workflows/release.yml"


def make_executable(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


class WarmUniversalReleaseBuildTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="warm-universal-build."))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.ws = self.tmp / "workspace"
        self.ws.mkdir(parents=True)
        (self.ws / "scripts/cmux-next").mkdir(parents=True)
        (self.ws / "scripts/ci/lib").mkdir(parents=True)
        shutil.copy2(SCRIPT, self.ws / "scripts/cmux-next/build-universal-release.sh")
        shutil.copy2(ROOT / "scripts/cmux-next/host_build_lock.py", self.ws / "scripts/cmux-next/host_build_lock.py")
        make_executable(
            self.ws / "scripts/ci/apfs_clone.py",
            """#!/usr/bin/env python3
import shutil, sys
shutil.copytree(sys.argv[1], sys.argv[2], symlinks=True)
""",
        )
        (self.ws / "scripts/ci/lib/swiftpm-seed.sh").write_text(
            """swiftpm_seed_package_cache() {
  mkdir -p "$2/artifacts"
  printf '%s\n' "$1|$2" >> "${TEST_LOG_DIR}/swiftpm-seed.log"
}
""",
            encoding="utf-8",
        )
        make_executable(
            self.ws / "scripts/ci/fleet-compilation-cache.sh",
            """#!/usr/bin/env bash
printf 'SWIFT_OTHER_PREFIX_MAPPINGS=%s=/^repo %s=/^dd\n' "$CMUX_FLEET_CAS_REPO_ROOT" "$CMUX_FLEET_CAS_DERIVED_DATA"
""",
        )
        self.bin_dir = self.tmp / "bin"
        self.log_dir = self.tmp / "logs"
        self.log_dir.mkdir(parents=True)
        make_executable(
            self.bin_dir / "xcodebuild",
            """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
log = Path(os.environ["TEST_LOG_DIR"]) / "xcodebuild.jsonl"
rec = {
    "args": sys.argv[1:],
    "XCBUILD_FILE_SYSTEM_MODE": os.environ.get("XCBUILD_FILE_SYSTEM_MODE"),
    "CMUX_NEXT_TUI_MODE": os.environ.get("CMUX_NEXT_TUI_MODE"),
    "CMUX_SKIP_ZIG_BUILD": os.environ.get("CMUX_SKIP_ZIG_BUILD"),
}
with log.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(rec) + "\n")
fail_first = os.environ.get("TEST_FAIL_FIRST_CACHED") == "1"
marker = Path(os.environ["TEST_LOG_DIR"]) / "failed-once"
if fail_first and "COMPILATION_CACHE_ENABLE_CACHING=YES" in sys.argv[1:] and not marker.exists():
    marker.write_text("1", encoding="utf-8")
    sys.exit(65)
sys.exit(0)
""",
        )

    def run_build(self, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {
            **os.environ,
            "PATH": f"{self.bin_dir}:{os.environ.get('PATH', '/usr/bin:/bin')}",
            "HOME": str(self.tmp / "home"),
            "RUNNER_TEMP": str(self.tmp / "runner-temp"),
            "TEST_LOG_DIR": str(self.log_dir),
            "CMUX_HOST_XCODE_ROOT": str(self.tmp / "host-xcode"),
            "CMUX_SKIP_HELPER_PREBUILD": "1",
        }
        (self.tmp / "home").mkdir(exist_ok=True)
        (self.tmp / "runner-temp").mkdir(exist_ok=True)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["bash", str(self.ws / "scripts/cmux-next/build-universal-release.sh")],
            cwd=self.ws,
            env=env,
            capture_output=True,
            text=True,
        )

    def read_invocations(self) -> list[dict]:
        path = self.log_dir / "xcodebuild.jsonl"
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]

    def test_cross_channel_seed_picks_freshest_warm_build_and_enables_incremental_flags(self) -> None:
        host_xcode = self.tmp / "host-xcode"
        host_xcode.mkdir(parents=True)
        older_dev = host_xcode / "dev/DerivedData/Build"
        (older_dev / "Intermediates.noindex/XCBuildData").mkdir(parents=True)
        (older_dev / "Intermediates.noindex/from-dev.o").write_text("dev", encoding="utf-8")
        os.utime(older_dev, (1_700_000_000, 1_700_000_000))
        os.utime(older_dev / "Intermediates.noindex", (1_700_000_000, 1_700_000_000))

        newer_nightly = host_xcode / "nightly-next/DerivedData/Build"
        (newer_nightly / "Intermediates.noindex/XCBuildData").mkdir(parents=True)
        (newer_nightly / "Intermediates.noindex/from-nightly.o").write_text("nightly", encoding="utf-8")
        (newer_nightly / "Products/Release/cmux.app").mkdir(parents=True)
        (newer_nightly / "Products/Release/cmux.app/stale").write_text("stale", encoding="utf-8")
        os.utime(newer_nightly, (1_750_000_000, 1_750_000_000))
        os.utime(newer_nightly / "Intermediates.noindex", (1_750_000_000, 1_750_000_000))
        os.utime(newer_nightly / "Products", (1_750_000_000, 1_750_000_000))

        first = self.run_build()
        self.assertEqual(first.returncode, 0, first.stderr)
        slot_dd = host_xcode / "release-universal"
        self.assertTrue((self.ws / "build-universal").is_symlink())
        self.assertEqual((self.ws / "build-universal").resolve(), slot_dd.resolve())
        self.assertTrue((slot_dd / "Build/Intermediates.noindex/from-nightly.o").is_file())
        self.assertFalse((slot_dd / "Build/Intermediates.noindex/XCBuildData").exists())
        self.assertFalse((slot_dd / "Build/Products/Release/cmux.app").exists())
        self.assertTrue((slot_dd / ".cmux-universal-built").is_file())

        seed_lines = (self.log_dir / "swiftpm-seed.log").read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(seed_lines), 1)
        self.assertIn(".spm-cache/.package-cache", seed_lines[0])

        invocations = self.read_invocations()
        self.assertEqual(len(invocations), 1)
        first_args = invocations[0]["args"]
        self.assertEqual(invocations[0]["XCBUILD_FILE_SYSTEM_MODE"], "checksum-only")
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", first_args)
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", first_args)
        self.assertIn("-packageCachePath", first_args)
        self.assertTrue(any("-enable-incremental-file-hashing" in a for a in first_args), first_args)

        second = self.run_build()
        self.assertEqual(second.returncode, 0, second.stderr)
        invocations = self.read_invocations()
        self.assertEqual(len(invocations), 2)
        second_args = invocations[1]["args"]
        self.assertEqual(invocations[1]["XCBUILD_FILE_SYSTEM_MODE"], "checksum-only")
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", second_args)
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=NO", second_args)
        self.assertTrue(any("-enable-incremental-file-hashing" in a for a in second_args), second_args)

    def test_cached_build_failure_retries_once_without_compilation_cache(self) -> None:
        result = self.run_build({"TEST_FAIL_FIRST_CACHED": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        invocations = self.read_invocations()
        self.assertEqual(len(invocations), 2)
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", invocations[0]["args"])
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=NO", invocations[1]["args"])

    def test_release_workflow_wires_build_universal_to_helper_script(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        steps = {step.get("name"): step for step in doc["jobs"]["build-universal"]["steps"]}
        build_step = steps["Build app (Release)"]
        self.assertIn("scripts/cmux-next/build-universal-release.sh", build_step["run"])
        self.assertIn("CMUX_DERIVED_DATA_SLOT", build_step["run"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
