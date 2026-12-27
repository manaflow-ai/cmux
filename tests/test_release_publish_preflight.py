#!/usr/bin/env python3
"""Offline deterministic unit tests for scripts/release_publish_preflight.py."""
from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import release_publish_preflight as preflight


FIXED_NOW = datetime(2026, 12, 16, 2, 0, 0, tzinfo=timezone.utc)

LIVE_APPCAST = """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>cmux Stable</title>
    <item>
      <title>Version 1.4.0</title>
      <sparkle:version>1400</sparkle:version>
      <sparkle:shortVersionString>1.4.0</sparkle:shortVersionString>
      <enclosure url="https://127.0.0.1/releases/cmux-macos.dmg" length="52428800" type="application/octet-stream" />
    </item>
  </channel>
</rss>
"""


class FakeClock:
    def __init__(self, ticks: list[float]) -> None:
        self._ticks = list(ticks)
        self._last = ticks[-1] if ticks else 0.0

    def __call__(self) -> float:
        if self._ticks:
            self._last = self._ticks.pop(0)
        return self._last


def _asset(
    variant: str,
    *,
    filename: str | None = None,
    bundle_id: str = "com.cmuxterm.app",
    size_bytes: int = 40 * 1024 * 1024,
    sha256: str | None = None,
    slices: list[str] | None = None,
    notary_status: str = "accepted",
    stapled: bool = True,
    syspolicy_ok: bool = True,
    path: str | None = None,
) -> dict:
    default_names = {
        "arm64": "cmux-macos-arm64.dmg",
        "x86_64": "cmux-macos-x86_64.dmg",
        "universal": "cmux-macos.dmg",
    }
    default_slices = {
        "arm64": ["arm64"],
        "x86_64": ["x86_64"],
        "universal": ["arm64", "x86_64"],
    }
    digest = sha256 or hashlib.sha256(f"fixture-{variant}".encode()).hexdigest()
    entry = {
        "filename": filename if filename is not None else default_names[variant],
        "bundle_id": bundle_id,
        "size_bytes": size_bytes,
        "sha256": digest,
        "expected_sha256": digest,
        "macho_slices": slices if slices is not None else default_slices[variant],
        "notarization": {
            "status": notary_status,
            "submission_id": f"sub-{variant}-001",
            "stapled": stapled,
            "syspolicy_ok": syspolicy_ok,
        },
    }
    if path is not None:
        entry["path"] = path
    return entry


def _manifest(*variants: str, channel: str = "stable", source_branch: str = "main", release_notes: str = "Fixes and improvements.") -> dict:
    return {
        "channel": channel,
        "source_branch": source_branch,
        "release_notes": release_notes,
        "assets": {v: _asset(v) for v in variants},
    }


def _readiness(
    *,
    online: int = 2,
    idle: int = 1,
    cert_expires: str = "2027-06-01T00:00:00Z",
    notary_expires: str = "2027-06-01T00:00:00Z",
    notary_revoked: bool = False,
    cert_present: bool = True,
    sparkle_ok: bool = True,
    r2_ok: bool = True,
) -> dict:
    return {
        "signer_pool": {"online": online, "idle": idle, "busy": max(0, online - idle)},
        "credentials": {
            "signing_certificate": {"present": cert_present, "expires_at": cert_expires},
            "notary_api_key": {
                "key_id_present": True,
                "issuer_id_present": True,
                "private_key_present": True,
                "revoked": notary_revoked,
                "expires_at": notary_expires,
            },
            "sparkle_key_present": sparkle_ok,
            "r2_credentials_present": r2_ok,
        },
    }


class ReleasePublishPreflightTests(unittest.TestCase):
    def test_happy_path_all_variants_passes(self) -> None:
        clock = FakeClock([10.0, 10.1, 10.2, 10.3])
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v1.4.1",
            target_version="1.4.1",
            target_build="1401",
            appcast_xml=LIVE_APPCAST,
            existing_tags=["v1.3.9", "v1.4.0"],
            existing_releases=[{"tag_name": "v1.4.0", "draft": False}],
            manifest=_manifest("arm64", "x86_64", "universal"),
            readiness=_readiness(),
            clock=clock,
            now_provider=lambda: FIXED_NOW,
        )
        self.assertEqual(report.status, "PASS")
        self.assertEqual(report.exit_code, 0)
        self.assertTrue(report.within_budget)
        self.assertEqual([c.status for c in report.checks], ["PASS", "PASS", "PASS"])
        rendered = preflight.format_report_lines(report)
        self.assertIn("PUBLISH PREFLIGHT [PASS]", rendered)
        self.assertIn("[PASS] version_monotonicity:", rendered)

    def test_rejects_sparkle_build_regression_and_tag_collision(self) -> None:
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="universal",
            target_tag="v1.4.0",
            target_version="1.4.0",
            target_build="1400",
            appcast_xml=LIVE_APPCAST,
            existing_tags=["v1.4.0"],
            existing_releases=[{"tag_name": "v1.4.0", "draft": False}],
            manifest=_manifest("universal"),
            readiness=_readiness(),
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
            now_provider=lambda: FIXED_NOW,
        )
        self.assertEqual(report.status, "FAIL")
        self.assertEqual(report.exit_code, 2)
        ver_check = report.checks[0]
        self.assertEqual(ver_check.status, "FAIL")
        self.assertIn("already exists", ver_check.summary)
        self.assertIn("strictly greater than live appcast build 1400", ver_check.summary)
        self.assertIn(">= 1401", ver_check.fix_command)

    def test_rejects_prerelease_version_on_stable_channel(self) -> None:
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="universal",
            target_tag="v1.5.0-rc.1",
            target_version="1.5.0-rc.1",
            target_build="1500",
            appcast_xml=LIVE_APPCAST,
            manifest=_manifest("universal"),
            readiness=_readiness(),
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
            now_provider=lambda: FIXED_NOW,
        )
        self.assertEqual(report.checks[0].status, "FAIL")
        self.assertIn("prerelease version", report.checks[0].summary)

    def test_rejects_missing_variant_and_macho_slice_mismatch(self) -> None:
        manifest = _manifest("arm64", "universal")
        manifest["assets"]["universal"]["macho_slices"] = ["arm64"]  # missing x86_64
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v1.4.1",
            target_version="1.4.1",
            target_build="1401",
            appcast_xml=LIVE_APPCAST,
            manifest=manifest,
            readiness=_readiness(),
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
            now_provider=lambda: FIXED_NOW,
        )
        asset_check = report.checks[1]
        self.assertEqual(asset_check.status, "FAIL")
        self.assertIn("missing required variant asset 'x86_64'", asset_check.summary)
        self.assertIn("missing Mach-O slices ['x86_64']", asset_check.summary)

    def test_refuses_nightly_and_rc_cross_contamination_for_stable(self) -> None:
        manifest = {
            "channel": "stable",
            "source_branch": "rc/v1.4.1",
            "release_notes": "Notes",
            "assets": {
                "universal": _asset(
                    "universal",
                    filename="cmux-nightly-macos.dmg",
                    bundle_id="com.cmuxterm.app.nightly",
                )
            },
        }
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="universal",
            target_tag="v1.4.1",
            target_version="1.4.1",
            target_build="1401",
            appcast_xml=LIVE_APPCAST,
            manifest=manifest,
            readiness=_readiness(),
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
            now_provider=lambda: FIXED_NOW,
        )
        asset_check = report.checks[1]
        self.assertEqual(asset_check.status, "FAIL")
        self.assertIn("source_branch 'rc/v1.4.1' is forbidden", asset_check.summary)
        self.assertIn("channel cross-contamination in filename", asset_check.summary)
        self.assertIn("bundle_id 'com.cmuxterm.app.nightly'", asset_check.summary)

    def test_verifies_local_file_sha256_size_notarization_and_release_notes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dmg = Path(tmp) / "cmux-macos.dmg"
            payload = b"CMUX-DMG-FIXTURE" * 100
            dmg.write_bytes(payload)
            bad_sha = "0" * 64
            manifest = {
                "channel": "stable",
                "source_branch": "main",
                "release_notes": "   ",
                "assets": {
                    "universal": _asset(
                        "universal",
                        size_bytes=len(payload),
                        sha256=bad_sha,
                        stapled=False,
                        notary_status="in progress",
                        path=str(dmg),
                    )
                },
            }
            report = preflight.run_preflight(
                channel="stable",
                variants_mode="universal",
                target_tag="v1.4.1",
                target_version="1.4.1",
                target_build="1401",
                appcast_xml=LIVE_APPCAST,
                manifest=manifest,
                readiness=_readiness(),
                min_asset_bytes=16,
                clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
                now_provider=lambda: FIXED_NOW,
            )
            asset_check = report.checks[1]
            self.assertEqual(asset_check.status, "FAIL")
            self.assertIn("release_notes is empty", asset_check.summary)
            self.assertIn("local file sha256", asset_check.summary)
            self.assertIn("notarization status is 'in progress'", asset_check.summary)
            self.assertIn("ticket is not stapled", asset_check.summary)

    def test_fails_when_signer_pool_offline_or_credentials_expired(self) -> None:
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="universal",
            target_tag="v1.4.1",
            target_version="1.4.1",
            target_build="1401",
            appcast_xml=LIVE_APPCAST,
            manifest=_manifest("universal"),
            readiness=_readiness(
                online=0,
                idle=0,
                cert_expires="2026-12-01T00:00:00Z",
                notary_revoked=True,
                r2_ok=False,
            ),
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
            now_provider=lambda: FIXED_NOW,
        )
        readiness_check = report.checks[2]
        self.assertEqual(readiness_check.status, "FAIL")
        self.assertIn("0 online runner(s)", readiness_check.summary)
        self.assertIn("signing certificate expired", readiness_check.summary)
        self.assertIn("marked revoked", readiness_check.summary)
        self.assertIn("R2 feed publication credentials are missing", readiness_check.summary)

    def test_warns_on_low_cert_headroom_and_busy_pool_and_honors_strict_warnings(self) -> None:
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="split",
            target_tag="v1.4.1",
            target_version="1.4.1",
            target_build="1401",
            appcast_xml=LIVE_APPCAST,
            manifest=_manifest("arm64", "x86_64"),
            readiness=_readiness(online=2, idle=0, cert_expires="2026-12-20T00:00:00Z"),
            strict_warnings=True,
            clock=FakeClock([0.0, 0.1, 0.2, 0.3]),
            now_provider=lambda: FIXED_NOW,
        )
        self.assertEqual(report.status, "WARN")
        self.assertEqual(report.exit_code, 3)
        self.assertEqual(report.checks[2].status, "WARN")
        self.assertIn("currently busy", report.checks[2].summary)
        self.assertIn("expires in", report.checks[2].summary)

    def test_enforces_budget_using_injected_fake_clock(self) -> None:
        # Virtual clock jumps past the 4.5s budget before asset and readiness checks run.
        clock = FakeClock([100.0, 105.0, 105.2, 105.5])
        report = preflight.run_preflight(
            channel="stable",
            variants_mode="universal",
            target_tag="v1.4.1",
            target_version="1.4.1",
            target_build="1401",
            appcast_xml=LIVE_APPCAST,
            manifest=_manifest("universal"),
            readiness=_readiness(),
            budget_seconds=4.5,
            clock=clock,
            now_provider=lambda: FIXED_NOW,
        )
        self.assertFalse(report.within_budget)
        self.assertEqual(report.status, "FAIL")
        self.assertEqual(report.exit_code, 2)
        self.assertIn("budget exceeded", report.checks[1].summary)

    def test_cli_json_and_exit_codes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            appcast_path = root / "appcast.xml"
            manifest_path = root / "manifest.json"
            readiness_path = root / "readiness.json"
            out_path = root / "report.json"

            appcast_path.write_text(LIVE_APPCAST, encoding="utf-8")
            manifest_path.write_text(json.dumps(_manifest("arm64")), encoding="utf-8")
            readiness_path.write_text(json.dumps(_readiness()), encoding="utf-8")

            proc = subprocess.run(
                [
                    sys.executable,
                    "-IB",
                    str(ROOT / "scripts/release_publish_preflight.py"),
                    "--channel",
                    "stable",
                    "--variants",
                    "arm64",
                    "--tag",
                    "v1.4.1",
                    "--version",
                    "1.4.1",
                    "--build",
                    "1401",
                    "--appcast-file",
                    str(appcast_path),
                    "--manifest",
                    str(manifest_path),
                    "--readiness-file",
                    str(readiness_path),
                    "--json",
                    "--json-out",
                    str(out_path),
                ],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["schema"], preflight.SCHEMA_VERSION)
            self.assertEqual(payload["status"], "PASS")
            self.assertTrue(out_path.is_file())

    def test_parallel_multi_variant_local_hashing_preserves_order_and_symlink_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arm_dmg = root / "arm64.dmg"
            x64_dmg = root / "x86_64.dmg"
            uni_link = root / "universal.dmg"
            arm_bytes = b"ARM64-DMG" * 1024
            x64_bytes = b"X8664-DMG" * 1024
            arm_dmg.write_bytes(arm_bytes)
            x64_dmg.write_bytes(x64_bytes)
            uni_link.symlink_to(arm_dmg)

            manifest = {
                "channel": "stable",
                "source_branch": "main",
                "release_notes": "Release notes.",
                "assets": {
                    "arm64": _asset(
                        "arm64",
                        size_bytes=len(arm_bytes),
                        sha256=hashlib.sha256(arm_bytes).hexdigest(),
                        path=str(arm_dmg),
                    ),
                    "x86_64": _asset(
                        "x86_64",
                        size_bytes=len(x64_bytes),
                        sha256="f" * 64,
                        path=str(x64_dmg),
                    ),
                    "universal": _asset(
                        "universal",
                        size_bytes=len(arm_bytes),
                        sha256=hashlib.sha256(arm_bytes).hexdigest(),
                        path=str(uni_link),
                    ),
                },
            }
            res = preflight.check_asset_completeness_and_channel_safety(
                channel="stable",
                variants_mode="all",
                manifest=manifest,
                min_asset_bytes=16,
            )
            self.assertEqual(res.status, "FAIL")
            self.assertNotIn("arm64: local file", res.summary)
            x64_pos = res.summary.index("x86_64: local file sha256")
            uni_pos = res.summary.index("universal: local asset path missing or symlink")
            self.assertLess(x64_pos, uni_pos)

        for bad in ("", "0", "01", "-5", "12a", "1\u00b2"):
            with self.assertRaises(ValueError):
                preflight.parse_build_number(bad)
        self.assertEqual(preflight.parse_build_number(" 1401 "), 1401)


if __name__ == "__main__":
    unittest.main()
