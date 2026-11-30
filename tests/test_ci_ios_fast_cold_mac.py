#!/usr/bin/env python3
"""The ios fast verdict reuses the fleet-built FFI on any Mac without a warm copy, and fails at once with no simulator.

Self-hosted Macs that start each job in a fresh workspace asked the build fleet for CmuxMobileLinkFFI on every run
(261-468 s), and a Mac with no iOS 26 simulator built the app cold until the 40 min limit cancelled the job
(jobs 141164860816, 141182027021, 2026-11-29)."""
from __future__ import annotations

from pathlib import Path
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]


def steps() -> list[dict]:
    wf = yaml.safe_load((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
    return wf["jobs"]["ios-fast"]["steps"]


def by_id(items: list[dict], sid: str) -> dict:
    return next(s for s in items if s.get("id") == sid)


class IosFastColdMac(unittest.TestCase):
    def test_the_fleet_ffi_is_read_by_any_mac_without_a_stamped_copy(self) -> None:
        run = by_id(steps(), "xcf-key")["run"]
        self.assertIn('"$stamp" != "$inputs $mtime"', run)
        self.assertIn(".ios-fast-verdict-ffi", run)
        self.assertIn('echo "fleet_key=cmux-next-ios-link-ffi-xcf-fleet-v1-${inputs}"', run)

    def test_the_derived_data_seed_stays_hosted_only(self) -> None:
        # The seed's DerivedData holds a hosted Mac's absolute workspace path.
        self.assertEqual(by_id(steps(), "dd-key")["if"], "${{ steps.xcf-key.outputs.hosted == 'true' }}")
        self.assertIn('echo "hosted=true"', by_id(steps(), "xcf-key")["run"])

    def test_the_stamp_matches_what_the_verdict_checks(self) -> None:
        script = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        self.assertIn("stamp=cmux-next-ios/CmuxMobileKit/Frameworks/.ios-fast-verdict-ffi", script)
        self.assertIn('"$(cat "$stamp")" == "$key $(mtime "$xcf/Info.plist")"', script)

    def test_no_simulator_fails_before_the_ffi_and_the_app_build(self) -> None:
        script = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        check = script.index('if [[ -n "$tests" ]] && ! python3 -I scripts/ci/ios_sim_udid.py >/dev/null; then')
        self.assertLess(check, script.index("bash scripts/ci/ios_link_ffi.sh"))
        self.assertLess(check, script.index("app_verdict || status=1"))


if __name__ == "__main__":
    unittest.main()
