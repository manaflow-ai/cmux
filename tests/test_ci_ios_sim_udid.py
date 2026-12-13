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
SHARED_PICKERS = [
    ".github/workflows/cmux-next-ios-kit.yml",
    ".github/workflows/ios-reliability-matrix.yml",
    "scripts/ci/ios-kit-sim-mac-test.sh",
    "scripts/ci/ios_fast_verdict.sh",
]
# billing's StoreKit slot makes its own iPhone each run instead (BillingStepTest).
BILLING = ".github/workflows/billing.yml"
CALLERS = [*SHARED_PICKERS, BILLING, "ci/steps.toml"]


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


class MakeTargetTest(unittest.TestCase):
    """2026-12-04, a fleet Mac's guest user: iOS runtimes present, no iPhone in the user's device set: make one."""

    @staticmethod
    def runtime(ident: str, build: str, phones: list[str], available: bool = True) -> dict:
        types = [{"identifier": f"com.apple.CoreSimulator.SimDeviceType.{p}", "productFamily": "iPhone"} for p in phones]
        types.append({"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Pro", "productFamily": "iPad"})
        return {"identifier": ident, "buildversion": build, "isAvailable": available, "supportedDeviceTypes": types}

    def test_the_pinned_runtime_and_its_newest_iphone(self) -> None:
        rs = [self.runtime(R26, "23F77", ["iPhone-17", "iPhone-16"]), self.runtime(R27, "24A434", ["iPhone-17"])]
        self.assertEqual(ios_sim_udid.make_target(rs, {"23F77"}),
                         ("com.apple.CoreSimulator.SimDeviceType.iPhone-17", R26))

    def test_with_no_pin_the_newest_available_runtime(self) -> None:
        rs = [self.runtime(R26, "23F77", ["iPhone-17"]), self.runtime(R27, "24A434", ["iPhone-17"], available=False)]
        self.assertEqual(ios_sim_udid.make_target(rs, set())[1], R26)

    def test_nothing_to_make_without_an_ios_runtime_with_iphones(self) -> None:
        self.assertIsNone(ios_sim_udid.make_target([self.runtime(R27, "24A434", [])], set()))
        self.assertIsNone(ios_sim_udid.make_target([], set()))

    def test_the_made_name_is_picked_next_time(self) -> None:
        self.assertTrue(ios_sim_udid.MADE_NAME.startswith("iPhone"))


class CallersTest(unittest.TestCase):
    def test_no_caller_pins_a_major_ios_version(self) -> None:
        for rel in CALLERS:
            text = (ROOT / rel).read_text()
            self.assertNotIn(".SimRuntime.iOS-26", text, rel)
            self.assertNotIn("iOS 26 iPhone", text, rel)

    def test_the_pickers_call_the_shared_script(self) -> None:
        for rel in SHARED_PICKERS:
            self.assertIn("ios_sim_udid.py", (ROOT / rel).read_text(), rel)


class BillingStepTest(unittest.TestCase):
    """StoreKit Testing keeps its transactions per simulator: on a reused host iPhone 3 of 10 StoreKit cases
    failed (run 46621826022, 2026-12-01), so billing's slot makes a fresh iPhone on the pinned-else-newest
    runtime and never takes the host's."""

    def step(self) -> str:
        text = (ROOT / BILLING).read_text()
        start = text.index("- name: StoreKit Testing (iOS simulator)")
        return text[start:text.index("\n      - name:", start + 1)]

    def test_the_storekit_step_makes_its_own_iphone(self) -> None:
        step = self.step()
        self.assertNotIn("ios_sim_udid.py 2>", step)
        self.assertNotIn('udid="$(python3 -I scripts/ci/ios_sim_udid.py', step)
        self.assertIn("scripts/ci/ios_sim_runtime.py --prefer-pin", step)
        self.assertIn('udid="$(xcrun simctl create "billing-storekit-', step)
        self.assertIn("simctl delete \"$udid\"", step)


if __name__ == "__main__":
    unittest.main()
