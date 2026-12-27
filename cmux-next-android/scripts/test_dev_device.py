"""Deterministic tests for dev_device.py using a fake adb transport only."""
from __future__ import annotations

import hashlib
import os
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parent
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))
DRIVER = runpy.run_path(str(SCRIPTS / "dev_device.py"))
Problem = DRIVER["Problem"]
Target = DRIVER["Target"]

ADB = "/fake/adb"
APP = "dev.cmux.android"
APK_DIGEST = "a" * 64


class FakeAdb:
    """A closed-world adb transport. Unexpected commands fail the test."""

    def __init__(self, *, serial="emulator-5554", transport="17", emulator=True):
        self.serial = serial
        self.transport = transport
        self.emulator = emulator
        self.discovery = []
        self.calls = []
        self.serial_reply = serial
        self.api = "35"
        self.abis = "arm64-v8a,x86_64"
        self.model = "Pixel Fixture"
        self.user = "0"
        self.packages = {}
        self.package_paths = {}
        self.package_data = {APP: "preserve-me"}
        self.install_digest = APK_DIGEST
        self.launch_status = "Status: ok"
        self.windows = [f"mCurrentFocus=Window{{abc u0 {APP}/.MainActivity}}"]
        self.launcher = None

    def _completed(self, argv, output="", code=0, error=""):
        return subprocess.CompletedProcess(argv, code, stdout=output.encode(), stderr=error.encode())

    def __call__(self, argv, **options):
        self.calls.append(list(argv))
        if argv[1:] == ["devices", "-l"]:
            return self._completed(argv, "List of devices attached\n" + "\n".join(self.discovery))
        if argv[:3] != [ADB, "-t", self.transport]:
            raise AssertionError(f"unexpected adb target: {argv}")
        command = argv[3:]
        if command == ["get-serialno"]:
            return self._completed(argv, self.serial_reply + "\n")
        if command[:2] == ["shell", "getprop"]:
            value = {
                "ro.kernel.qemu": "1" if self.emulator else "0",
                "ro.boot.qemu": "1" if self.emulator else "0",
                "ro.build.version.sdk": self.api,
                "ro.product.cpu.abilist": self.abis,
                "ro.product.model": self.model,
            }.get(command[2], "")
            return self._completed(argv, value + "\n")
        if command == ["shell", "am", "get-current-user"]:
            return self._completed(argv, self.user + "\n")
        if command[:4] == ["shell", "pm", "list", "packages"]:
            app = command[-1]
            return self._completed(argv, (f"package:{app}\n" if app in self.packages else ""))
        if command[:4] == ["shell", "pm", "path", "--user"]:
            app = command[-1]
            if app not in self.packages:
                return self._completed(argv, "", 1)
            return self._completed(argv, self.package_paths.get(app, "package:/data/app/cmux/base.apk") + "\n")
        if command[:2] == ["shell", "sha256sum"]:
            path = command[2]
            app = next((name for name, value in self.package_paths.items() if value[len("package:"):] == path), None)
            digest = self.packages.get(app, "")
            return self._completed(argv, f"{digest}  {path}\n")
        if command[:3] == ["shell", "cmd", "package"]:
            return self._completed(argv, (self.launcher or "") + "\n")
        if command[:2] == ["shell", "am"] and command[2] == "start":
            return self._completed(argv, self.launch_status + "\n")
        if command == ["shell", "dumpsys", "window"]:
            return self._completed(argv, self.windows.pop(0) if len(self.windows) > 1 else self.windows[0])
        if command[0] == "install":
            apk = command[-1]
            app = self.install_app
            self.packages[app] = self.install_digest
            self.package_paths[app] = "package:/data/app/cmux/base.apk"
            return self._completed(argv, "Success\n")
        raise AssertionError(f"unexpected adb command: {command}")


class DevDeviceTests(unittest.TestCase):
    def setUp(self):
        self.fake = FakeAdb()
        self.patch = patch.object(subprocess, "run", side_effect=self.fake)
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def target(self, *, emulator=True, serial="emulator-5554"):
        return Target(ADB, "17", serial, "device", emulator)

    def install(self, target, app=APP, digest=APK_DIGEST, *, test=False):
        with tempfile.TemporaryDirectory() as directory:
            apk = Path(directory) / "app.apk"
            apk.write_bytes(b"fixture")
            self.fake.install_app = app
            self.fake.install_digest = digest
            return target.install(app, apk, digest, test=test)

    def test_discovery_keeps_emulators_and_usb_and_rejects_network_transports(self):
        usb = "ABC123               device usb:1-2 product:fixture model:Phone transport_id:18"
        self.fake.discovery = [
            "emulator-5554 device product:sdk_gphone model:sdk_gphone transport_id:17",
            usb,
            "192.0.2.4:5555 device product:remote model:remote transport_id:19",
            "wifi-serial device product:remote model:remote transport_id:20",
        ]
        devices = DRIVER["targets"](ADB)
        self.assertEqual([item.serial for item in devices], ["emulator-5554", "ABC123"])
        self.assertEqual(devices[0].label, "emulator-5554")
        self.assertEqual(devices[1].label, "usb-" + DRIVER["fingerprint"]("ABC123")[:10])
        self.assertNotIn("ABC123", repr(devices[1]))
        self.assertNotIn("ABC123", devices[1].label.replace("usb-", ""))

    def test_usb_label_is_stable_and_serial_is_not_exposed(self):
        first = Target(ADB, "18", "PHONE-SECRET", "device", False)
        second = Target(ADB, "18", "PHONE-SECRET", "device", False)
        self.assertEqual(first.label, second.label)
        self.assertEqual(first.label, "usb-" + hashlib.sha256(b"cmux-android-usb-v1:PHONE-SECRET").hexdigest()[:10])
        self.assertNotIn("PHONE-SECRET", repr(first))

    def test_select_does_not_select_network_or_multiple_targets(self):
        emulator = self.target()
        usb = Target(ADB, "18", "ABC123", "device", False)
        with self.assertRaisesRegex(Problem, "More than one Android emulator"):
            DRIVER["select"]([emulator, self.target(serial="emulator-5556")])
        self.assertEqual(DRIVER["select"]([emulator, usb]), [emulator])
        with self.assertRaisesRegex(Problem, "No matching USB"):
            DRIVER["select"]([emulator], usb=True)

    def test_check_refuses_unauthorized_offline_and_changed_transport(self):
        for state, message in (("unauthorized", "Unlock"), ("offline", "offline")):
            with self.subTest(state=state):
                with self.assertRaisesRegex(Problem, message):
                    Target(ADB, "17", "emulator-5554", state, True).check()
        self.fake.serial_reply = "emulator-5556"
        with self.assertRaisesRegex(Problem, "transport changed"):
            self.target().check()

    def test_check_refuses_target_type_api_and_abi_changes(self):
        self.fake.emulator = False
        with self.assertRaisesRegex(Problem, "Target type changed"):
            self.target().check()
        self.fake.emulator = True
        self.fake.api = "27"
        with self.assertRaisesRegex(Problem, "API 28"):
            self.target().check()
        self.fake.api = "35"
        self.fake.abis = "armeabi-v7a"
        with self.assertRaisesRegex(Problem, "arm64-v8a"):
            self.target().check()

    def test_first_install_uses_user_and_launcher_without_erasing_data(self):
        target = self.target()
        self.fake.launcher = f"{APP}/dev.cmux.android.MainActivity"
        result = self.install(target)
        install_calls = [call for call in self.fake.calls if "install" in call]
        self.assertEqual(len(install_calls), 1)
        self.assertEqual(install_calls[0][3:-1], ["install", "--user", "0"])
        self.assertEqual(result["changed"], True)
        self.assertEqual(result["launcher"], f"{APP}/dev.cmux.android.MainActivity")
        self.assertEqual(self.fake.package_data[APP], "preserve-me")
        self.assertFalse(any("clear" in call or "uninstall" in call or "wipe" in call for call in self.fake.calls))

    def test_update_uses_replace_flag_and_preserves_existing_data(self):
        target = self.target()
        self.fake.packages[APP] = "b" * 64
        self.fake.package_paths[APP] = "package:/data/app/cmux/base.apk"
        self.fake.launcher = f"{APP}/dev.cmux.android.MainActivity"
        result = self.install(target, digest=APK_DIGEST)
        install_calls = [call for call in self.fake.calls if "install" in call]
        self.assertEqual(install_calls[0][3:-1], ["install", "-r", "--user", "0"])
        self.assertTrue(result["changed"])
        self.assertEqual(self.fake.package_data[APP], "preserve-me")
        self.assertFalse(any(flag in install_calls[0] for flag in ("-d", "-g", "--wipe-data")))

    def test_matching_digest_skips_install(self):
        target = self.target()
        self.fake.packages[APP] = APK_DIGEST
        self.fake.package_paths[APP] = "package:/data/app/cmux/base.apk"
        self.fake.launcher = f"{APP}/dev.cmux.android.MainActivity"
        result = self.install(target)
        self.assertFalse(result["changed"])
        self.assertFalse(any("install" in call for call in self.fake.calls))

    def test_test_apk_is_refused_on_usb_and_allowed_only_with_t_flag(self):
        usb = self.target(emulator=False, serial="ABC123")
        with self.assertRaisesRegex(Problem, "dedicated emulator"):
            self.install(usb, app=f"{APP}.test", test=True)
        target = self.target()
        result = self.install(target, app=f"{APP}.test", test=True)
        self.assertTrue(result["changed"])
        install_calls = [call for call in self.fake.calls if "install" in call]
        self.assertIn("-t", install_calls[-1])

    def test_digest_and_launcher_validation_fail_closed(self):
        target = self.target()
        self.fake.package_paths[APP] = "package:/data/app/cmux/base.apk"
        self.fake.launcher = "other/.MainActivity"
        with self.assertRaisesRegex(Problem, "matching launcher"):
            self.install(target)
        self.fake.launcher = f"{APP}/dev.cmux.android.MainActivity"
        self.fake.package_paths[APP] = "package:/data/app/cmux/split.apk"
        with self.assertRaisesRegex(Problem, "package layout"):
            self.install(target)

    def test_launch_status_scene_and_appearance_are_pinned(self):
        target = self.target()
        target.launch(APP, scene="chief", appearance="dark")
        launch = [call for call in self.fake.calls if call[3:5] == ["shell", "am"]][-1]
        self.assertEqual(launch[3:], ["shell", "am", "start", "--user", "0", "-W", "-n",
                                      f"{APP}/dev.cmux.android.MainActivity", "--es", "screen", "chief",
                                      "--es", "appearance", "dark"])

    def test_cold_start_waits_for_exact_tag_and_activity_after_am_timeout(self):
        self.fake.launch_status = "Status: timeout"
        self.fake.windows = ["mCurrentFocus=null", f"mCurrentFocus=Window{{abc u0 {APP}/.MainActivity}}",
                             f"mCurrentFocus=Window{{abc u0 {APP}.tdaily/{APP}.MainActivity}}"]
        with patch("time.sleep") as wait:
            self.target().launch(APP + ".tdaily")
        self.assertEqual(wait.call_count, 2)
        self.fake.windows = ["mCurrentFocus=null"]
        with patch("time.monotonic", side_effect=[0, 36]), self.assertRaisesRegex(Problem, "visible"):
            self.target().launch(APP)

    def test_local_tools_do_not_inherit_remote_selectors_or_secrets(self):
        with patch.dict(os.environ, {"ADB_SERVER_SOCKET": "nonlocal", "ANDROID_SERIAL": "other",
                                     "CMUX_UITEST_STACK_PASSWORD": "example", "PATH": "/local"}, clear=True):
            self.assertEqual(DRIVER["tool_environment"](), {"PATH": "/local"})

    def test_launch_rejects_scene_or_appearance_on_usb_and_bad_status(self):
        usb = self.target(emulator=False, serial="ABC123")
        self.fake.serial_reply = "ABC123"
        with self.assertRaisesRegex(Problem, "Target type changed"):
            usb.launch(APP, scene="chief")
        self.fake.serial_reply = "emulator-5554"
        with self.assertRaisesRegex(Problem, "Appearance requires"):
            self.target().launch(APP, appearance="dark")
        self.fake.launch_status = "Status: failed"
        with self.assertRaisesRegex(Problem, "confirm launch"):
            self.target().launch(APP)

    def test_command_redacts_serial_and_device_output(self):
        failure = subprocess.CompletedProcess([], 1, stdout=b"ABC123 secret", stderr=b"private")
        with patch.object(subprocess, "run", return_value=failure), self.assertRaisesRegex(Problem, "exit 1") as caught:
            DRIVER["command"]([ADB, "-t", "18", "shell"], "debug operation")
        self.assertNotIn("ABC123", str(caught.exception))
        self.assertNotIn("private", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
