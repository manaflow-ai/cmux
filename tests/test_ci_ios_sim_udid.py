#!/usr/bin/env python3
"""The CI iPhone pick takes any available iOS runtime: the pinned build first, else the newest.

Every simulator picker took only an iOS 26 runtime, so a fleet Mac whose iPhones were all on iOS 27 failed the
iOS fast verdict with "no available iOS 26 iPhone simulator" (cmux#68439, job 141632063570, 2026-11-30) though
Xcode 27.2 runs both. Leo: "who cares about 26? we have 27.2 xcode and 27 ios simulators"."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ios_sim_udid", ROOT / "scripts/ci/ios_sim_udid.py")
ios_sim_udid = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ios_sim_udid)

R26 = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
R27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
RUNTIMES = [{"identifier": R26, "buildversion": "23F77"}, {"identifier": R27, "buildversion": "24A434"}]
CALLERS = [
    ".github/workflows/cmux-next-ios-kit.yml",
    ".github/workflows/ios-reliability-matrix.yml",
    ".github/workflows/billing.yml",
    "scripts/ci/ios-kit-sim-mac-test.sh",
    "scripts/ci/ios_fast_verdict.sh",
    "ci/steps.toml",
]


def phone(name: str, udid: str) -> dict:
    return {"name": name, "udid": udid, "isAvailable": True}


class PickTest(unittest.TestCase):
    def test_only_ios_27_iphones_are_used(self) -> None:
        devices = {R27: [phone("iPhone 17", "U27")]}
        self.assertEqual(ios_sim_udid.pick(devices, RUNTIMES, {"23F77"}), "U27")

    def test_the_pinned_runtime_wins_over_a_newer_one(self) -> None:
        devices = {R26: [phone("iPhone 17", "U26")], R27: [phone("iPhone 17", "U27")]}
        self.assertEqual(ios_sim_udid.pick(devices, RUNTIMES, {"23F77"}), "U26")

    def test_with_no_pin_the_newest_runtime_wins(self) -> None:
        devices = {R26: [phone("iPhone 17", "U26")], R27: [phone("iPhone 17", "U27")]}
        self.assertEqual(ios_sim_udid.pick(devices, RUNTIMES, set()), "U27")

    def test_ipads_other_platforms_and_unavailable_devices_are_skipped(self) -> None:
        devices = {
            R27: [phone("iPad Pro", "PAD"), {"name": "iPhone 16", "udid": "OFF", "isAvailable": False}],
            "com.apple.CoreSimulator.SimRuntime.watchOS-12-0": [phone("iPhone-ish", "W")],
        }
        self.assertEqual(ios_sim_udid.pick(devices, RUNTIMES, set()), "")

    def test_version_compares_numerically(self) -> None:
        devices = {"com.apple.CoreSimulator.SimRuntime.iOS-26-10": [phone("iPhone 17", "NEW")],
                   "com.apple.CoreSimulator.SimRuntime.iOS-26-9": [phone("iPhone 17", "OLD")]}
        self.assertEqual(ios_sim_udid.pick(devices, [], set()), "NEW")


class CallersTest(unittest.TestCase):
    def test_no_caller_pins_a_major_ios_version(self) -> None:
        for rel in CALLERS:
            text = (ROOT / rel).read_text()
            self.assertNotIn(".SimRuntime.iOS-26", text, rel)
            self.assertNotIn("iOS 26 iPhone", text, rel)

    def test_the_pickers_call_the_shared_script(self) -> None:
        for rel in CALLERS[:5]:
            self.assertIn("ios_sim_udid.py", (ROOT / rel).read_text(), rel)


if __name__ == "__main__":
    unittest.main()
