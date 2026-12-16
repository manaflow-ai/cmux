#!/usr/bin/env python3
"""Tests for scripts/release_real_binary_canary.py and scripts/check_release_producer_seam.py.

Runs the real zero-mock canary against the host OS binaries (executing real Xcode/macOS
binaries on darwin, and real cross-platform binaries while gracefully skipping macOS-only
probes on Linux) plus CLI contract tests for the producer-SHA seam drift detector.
"""
from __future__ import annotations

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
for rel in ("scripts", "scripts/ci"):
    p = str(ROOT / rel)
    if p not in sys.path:
        sys.path.insert(0, p)

import check_release_producer_seam as producer_seam  # noqa: E402
import release_real_binary_canary as canary  # noqa: E402
import release_toolchain_preflight as toolchain_preflight  # noqa: E402


class RealBinaryCanaryTests(unittest.TestCase):
    def test_live_host_zero_mock_canary_passes(self) -> None:
        """Execute the real (zero-mock) canary against this host's actual binaries."""
        report = canary.run_canary()
        self.assertEqual(report.status, "PASS", canary.format_report(report))
        self.assertEqual(report.exit_code, 0)

        by_name = {c.name: c for c in report.checks}
        # Cross-platform real-binary probes MUST PASS everywhere.
        for name in (
            "real_find_bundle_permissions",
            "real_bash_symlink_workspace_identity",
            "real_sha256_cli",
        ):
            self.assertEqual(by_name[name].status, "PASS", f"{name}: {by_name[name].summary}")

        # macOS-only real-binary probes MUST PASS on darwin and gracefully SKIP on non-darwin.
        mac_names = (
            "preflight_xcode_notary_stapler",
            "real_xcrun_stapler_usage",
            "real_xcrun_notarytool",
            "real_codesign",
            "real_lipo",
            "real_hdiutil",
        )
        expected_mac_status = "PASS" if sys.platform == "darwin" else "SKIP"
        for name in mac_names:
            self.assertEqual(
                by_name[name].status,
                expected_mac_status,
                f"{name} on {sys.platform}: {by_name[name].summary}",
            )

    def test_linux_platform_skips_macos_probes_unless_require_macos(self) -> None:
        """On Linux, macOS probes skip cleanly by default and fail closed under require_macos=True."""
        skipped = canary.run_canary(platform_name="linux", require_macos=False)
        self.assertEqual(skipped.status, "PASS")
        self.assertEqual(skipped.exit_code, 0)
        mac_checks = [c for c in skipped.checks if c.platform_scope == "macos"]
        self.assertTrue(mac_checks)
        self.assertTrue(all(c.status == "SKIP" for c in mac_checks))

        enforced = canary.run_canary(platform_name="linux", require_macos=True)
        self.assertEqual(enforced.status, "FAIL")
        self.assertEqual(enforced.exit_code, 2)
        self.assertTrue(all(c.status == "FAIL" for c in enforced.checks if c.platform_scope == "macos"))

    def test_canary_cli_json_output(self) -> None:
        """CLI --json emits valid schema and exits 0 on the host."""
        proc = subprocess.run(
            [sys.executable, str(ROOT / "scripts/release_real_binary_canary.py"), "--json"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        payload = json.loads(proc.stdout)
        self.assertEqual(payload["schema"], canary.SCHEMA_VERSION)
        self.assertEqual(payload["status"], "PASS")
        self.assertGreaterEqual(len(payload["checks"]), 9)

    def test_canary_fails_closed_when_stapler_breaks(self) -> None:
        """If stapler stops matching Apple's exit-64 Usage contract, the darwin canary fails closed."""
        ticks = [1.0, 1.1]

        def fake_clock() -> float:
            return ticks.pop(0) if ticks else 1.1

        def broken_run(argv, _timeout):
            if argv[-1] == "stapler":
                return toolchain_preflight.CmdOutput(1, "", "stapler crashed\n")
            if argv[-1] == "-p":
                return toolchain_preflight.CmdOutput(0, "/Applications/Xcode.app/Contents/Developer\n")
            if "--find" in argv:
                return toolchain_preflight.CmdOutput(0, f"/Applications/Xcode.app/Contents/Developer/usr/bin/{argv[-1]}\n")
            if "notarytool" in argv:
                return toolchain_preflight.CmdOutput(0, "1.1.4 (43)\n")
            if argv[-1] == "/usr/bin/true" and "-archs" in argv:
                return toolchain_preflight.CmdOutput(0, "arm64 x86_64\n")
            if argv[-1] == "help":
                return toolchain_preflight.CmdOutput(0, "convert imageinfo\n")
            return toolchain_preflight.CmdOutput(0, "ok\n")

        report = canary.run_canary(
            platform_name="darwin",
            run_cmd=broken_run,
            which=lambda name: f"/usr/bin/{name}",
            clock=fake_clock,
        )
        self.assertEqual(report.status, "FAIL")
        self.assertEqual(report.exit_code, 2)
        by_name = {c.name: c for c in report.checks}
        self.assertEqual(by_name["real_xcrun_stapler_usage"].status, "FAIL")
        self.assertEqual(by_name["preflight_xcode_notary_stapler"].status, "FAIL")

    def test_producer_seam_cli_offline_file_mode(self) -> None:
        """check_release_producer_seam.py CLI detects in-sync vs drifted producer trees offline."""
        tmp = Path(tempfile.mkdtemp(prefix="cmux-producer-seam-cli-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)

        (tmp / ".github/workflows").mkdir(parents=True)
        (tmp / ".github/scripts").mkdir(parents=True)
        (tmp / "scripts/cmux-next").mkdir(parents=True)

        wf_bytes = b"name: Release macOS app\n"
        prep_bytes = b"# prepare\n"
        tag_bytes = b"# tag\n"
        arm_bytes = b"# arm64\n"

        (tmp / ".github/workflows/release.yml").write_bytes(wf_bytes)
        (tmp / ".github/scripts/public_release_prepare.py").write_bytes(prep_bytes)
        (tmp / ".github/scripts/public_release_tag.py").write_bytes(tag_bytes)
        (tmp / "scripts/cmux-next/appcast-require-arm64.py").write_bytes(arm_bytes)

        publisher_file = tmp / "public_release_publish.py"
        publisher_file.write_text(
            f'PRODUCER = ".github/workflows/release.yml"\n'
            f'BLOBS = {{\n'
            f'    PRODUCER: "{producer_seam.git_blob_sha_bytes(wf_bytes)}",\n'
            f'    ".github/scripts/public_release_prepare.py": "{producer_seam.git_blob_sha_bytes(prep_bytes)}",\n'
            f'    ".github/scripts/public_release_tag.py": "{producer_seam.git_blob_sha_bytes(tag_bytes)}",\n'
            f'    "scripts/cmux-next/appcast-require-arm64.py": "{producer_seam.git_blob_sha_bytes(arm_bytes)}",\n'
            f'}}\n',
            encoding="utf-8",
        )

        # In-sync -> exit 0.
        ok = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts/check_release_producer_seam.py"),
                "--repo-root",
                str(tmp),
                "--publisher-file",
                str(publisher_file),
                "--strict",
                "--json",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        self.assertTrue(json.loads(ok.stdout)["in_sync"])

        # Edit release.yml -> fails closed (exit 2) when --changed-files includes release.yml.
        (tmp / ".github/workflows/release.yml").write_bytes(b"name: Release macOS app (edited)\n")
        drifted = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts/check_release_producer_seam.py"),
                "--repo-root",
                str(tmp),
                "--publisher-file",
                str(publisher_file),
                "--changed-files",
                ".github/workflows/release.yml",
                "--json",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(drifted.returncode, 2, drifted.stdout + drifted.stderr)
        payload = json.loads(drifted.stdout)
        self.assertFalse(payload["in_sync"])
        self.assertEqual(payload["status"], "FAIL")
        self.assertEqual([d["path"] for d in payload["drifted_files"]], [".github/workflows/release.yml"])


if __name__ == "__main__":
    unittest.main()
