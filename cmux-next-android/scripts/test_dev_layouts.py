"""Exercise layout isolation and the exact JUnit evidence contract without adb."""
from __future__ import annotations

import hashlib
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import dev_layouts as layouts
import dev_verify as verify
from test_dev_verify import CANARY, OWNER, PACKAGE, case, end, passed_tests

PHONE = {"FixtureTest#first", "FixtureTest#second"}
HASHES = {"app_sha256": "a" * 64, "test_sha256": "b" * 64}


class Emulator:
    """Model one transport, explicit settings, and Android's separate physical/override values."""
    emulator = True
    kind = "emulator"
    user = "10"
    physical = {"size": "1080x2400", "density": "440"}
    interrupt = None
    on_batch = None
    outcome = 0

    def __init__(self):
        self.values = {"size": "720x1440", "density": "reset",
                       "accelerometer_rotation": "null", "user_rotation": "3"}
        self.digests = {PACKAGE: HASHES["app_sha256"], PACKAGE + ".test": HASHES["test_sha256"]}
        self.batches = []
        self.changes = []

    def check(self):
        return {"kind": self.kind, "api": 35, "abi": "x86_64", "model": CANARY}

    def current_user(self):
        return self.user

    def installed_digest(self, package, user):
        assert user == self.user
        return self.digests[package]

    def shell(self, *args, timeout=None):
        if args[0] == "wm":
            key = args[1]
            if len(args) == 2:
                value = self.values[key]
                return f"Physical {key}: {self.physical[key]}" + (
                    "" if value == "reset" else f"\nOverride {key}: {value}")
            value = args[2]
        elif args[0] == "settings":
            assert args[1:3] == ("--user", self.user) and args[4] == "system"
            key = args[5]
            if args[3] == "get":
                return self.values[key]
            assert args[3] in ("put", "delete")
            value = "null" if args[3] == "delete" else args[6]
        else:
            assert args[:8] == ("am", "instrument", "--user", self.user, "-w", "-r", "-e", "class")
            assert args[9] == PACKAGE + ".test/" + verify.RUNNER
            selectors = args[8].split(",")
            self.batches.append((self.values.copy(), selectors))
            if self.on_batch:
                self.on_batch()
            out = ""
            for selector in selectors:
                owner, method = selector.split("#")
                result = self.outcome if method == "first" else 0
                out += case(method, result, len(selectors)).replace(OWNER, owner)
            return out + end(len(selectors), int(self.outcome == -2 and "FixtureTest#first" in args[8]))
        self.changes.append(args)
        self.values[key] = value
        if self.interrupt == key:
            self.interrupt = None
            raise KeyboardInterrupt
        return ""


class LayoutTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.results = self.root / "results"
        self.device = Emulator()
        self.original = self.device.values.copy()
        directory = self.root / "app/src/androidTest/java/dev/cmux/android"
        directory.mkdir(parents=True)
        for selector in sorted(PHONE | layouts.WIDE):
            owner, method = selector.split("#")
            with (directory / f"{owner}.kt").open("a") as f:
                f.write(f"@Test fun {method}() {{}}\n")

    def exercise(self):
        with patch.object(verify, "ANDROID", self.root):
            return verify.run_layout_tests(self.device, PACKAGE, results_dir=self.results, **HASHES)

    def test_real_inventory_is_partitioned_once_and_special_fixtures_are_excluded(self):
        inventory = verify._expected(verify.test_classes([]))
        expected = {owner.split(".")[-1] + "#" + method for owner, method in inventory}
        batches = layouts.plan(inventory)
        seen = []
        for number, (layout, index, selectors) in enumerate(batches, 1):
            self.assertEqual(index, number)
            self.assertTrue(0 < len(selectors) <= 24)
            self.assertLessEqual(len(verify.test_classes(selectors)), 3500)
            for selector in selectors:
                self.assertEqual(layout, layouts.TABLET if selector in layouts.WIDE else layouts.PHONE)
                self.assertNotIn(selector.split("#")[0], ("SceneCaptureTest", "LocalMacLinkDeviceTest"))
            seen.extend(selectors)
        self.assertCountEqual(seen, expected)
        self.assertTrue(any(s.startswith("AgentChatHeaderDeviceTest#") for s in seen))
        self.assertEqual(batches, layouts.plan(inventory))
        with self.assertRaises(verify.Problem):
            layouts.plan({item for item in inventory if not item[1].startswith("wide")})

    def test_result_files_are_private_per_batch_and_replayable_by_the_matrix(self):
        result = self.exercise()
        self.assertEqual((result["passed"], result["skipped"]), (len(PHONE | layouts.WIDE), 0))
        self.assertEqual(passed_tests([self.results]), PHONE | layouts.WIDE)
        self.assertEqual(stat.S_IMODE(self.results.stat().st_mode), 0o700)
        self.assertNotIn(CANARY, str(result))
        self.assertEqual(len(self.device.batches), 2)
        for i, layout in enumerate((layouts.PHONE, layouts.TABLET)):
            config, selectors = self.device.batches[i]
            self.assertEqual(config, {"size": layout.size, "density": layout.density,
                                      "accelerometer_rotation": "0", "user_rotation": "0"})
            self.assertCountEqual(selectors, ["dev.cmux.android." + s for s in (PHONE if i == 0 else layouts.WIDE)])
            report = result["batches"][i]
            self.assertEqual(report["report"], f"TEST-{layout.name}-{i + 1:03}.xml")
            file = self.results / report["report"]
            self.assertEqual(report["junitSha256"], hashlib.sha256(file.read_bytes()).hexdigest())
            self.assertEqual(stat.S_IMODE(file.stat().st_mode), 0o600)
            self.assertNotIn(CANARY, file.read_text())
            self.assertEqual({p.get("name"): p.get("value") for p in ET.parse(file).iter("property")}, {
                "android.api": "35", "android.abi": "x86_64", "android.size": layout.size,
                "android.layout": layout.name, "android.density": layout.density, "android.batch": str(i + 1),
                "app.sha256": HASHES["app_sha256"], "test.sha256": HASHES["test_sha256"]})
        self.assertEqual(self.device.values, self.original)
        self.assertIn(("settings", "--user", "10", "delete", "system", "accelerometer_rotation"), self.device.changes)
        self.assertIn(("wm", "density", "reset"), self.device.changes)
        self.assertIn(("wm", "size", "720x1440"), self.device.changes)

    def test_interrupted_mutation_and_interrupted_test_both_restore_exact_overrides(self):
        self.device.interrupt = "density"
        with self.assertRaises(KeyboardInterrupt):
            self.exercise()
        self.assertFalse(self.device.batches)
        self.assertEqual(self.device.values, self.original)
        self.results = self.root / "second"
        self.original.update(size="reset", density="390", user_rotation="0")
        self.device.values = self.original.copy()

        def interrupt():
            self.device.values["user_rotation"] = "1"
            raise KeyboardInterrupt

        self.device.on_batch = interrupt
        with self.assertRaises(KeyboardInterrupt):
            self.exercise()
        self.assertEqual(self.device.values, self.original)

    def test_failed_and_skipped_methods_fail_the_run_but_leave_independent_tablet_proof(self):
        for code, tag in ((-2, "failure"), (-4, "skipped")):
            with self.subTest(code=code):
                self.results = self.root / tag
                self.device.outcome = code
                with self.assertRaisesRegex(verify.Problem, "TEST-phone-001") as caught:
                    self.exercise()
                self.assertNotIn(CANARY, str(caught.exception))
                self.assertIsNotNone(ET.parse(self.results / "TEST-phone-001.xml").find("testcase/" + tag))
                self.assertEqual(passed_tests([self.results]), (PHONE - {"FixtureTest#first"}) | layouts.WIDE)
                self.assertEqual(self.device.values, self.original)

    def test_postflight_apk_or_layout_drift_invalidates_the_entire_batch(self):
        for key in ("size", PACKAGE, PACKAGE + ".test"):
            with self.subTest(key=key):
                self.device = Emulator()
                self.results = self.root / key
                source = self.device.values if key == "size" else self.device.digests
                self.device.on_batch = lambda: source.update({key: "400x800" if key == "size" else "f" * 64})
                with self.assertRaises(verify.Problem):
                    self.exercise()
                self.assertEqual(len(self.device.batches), 1)
                self.assertEqual(passed_tests([self.results]), set())
                self.assertEqual(len(ET.parse(self.results / "TEST-phone-001.xml").findall("testcase/error")), len(PHONE))
                self.assertEqual(self.device.values, self.original)

    def test_usb_changed_transport_or_user_and_wrong_apks_never_mutate_settings(self):
        self.device.emulator = False
        with self.assertRaises(verify.Problem):
            self.exercise()
        self.device.emulator = True
        self.device.kind = "USB"
        with self.assertRaises(verify.Problem):
            self.exercise()
        self.device.kind = "emulator"
        with self.assertRaises(verify.Problem), layouts.configured(self.device, "0", layouts.PHONE):
            self.fail("active Android user changed")
        self.device.digests[PACKAGE] = "e" * 64
        with self.assertRaises(verify.Problem):
            self.exercise()
        self.assertFalse(self.device.changes)
        self.assertFalse(self.results.exists())

    def test_existing_or_symlinked_directory_and_unreadable_settings_fail_closed(self):
        self.results.mkdir()
        with self.assertRaises(verify.Problem):
            self.exercise()
        self.results = self.root / "symlink"
        self.results.symlink_to(self.root / "missing")
        with self.assertRaises(verify.Problem):
            self.exercise()
        self.results = self.root / "new"
        self.device.values["density"] = CANARY
        with self.assertRaises(verify.Problem) as caught:
            self.exercise()
        self.assertNotIn(CANARY, str(caught.exception))
        self.assertFalse(self.device.changes)
        self.assertFalse(self.device.batches)


if __name__ == "__main__":
    unittest.main()
