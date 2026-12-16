#!/usr/bin/env python3
"""Run the capture tool's emulator checks against a fake adb transport."""

from __future__ import annotations

from pathlib import Path
import base64
import json
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch

capture = runpy.run_path(str(Path(__file__).with_name("capture-scenes.py")))
Emulator = capture["Emulator"]
ADB = "/fake/adb"
SERIAL = "emulator-5578"


class CaptureDiagnosticsTests(unittest.TestCase):
    def test_reports_verifier_failures_without_repeating_device_data(self):
        output = b"java.lang.VerifyError: private fixture data\nProcess crashed"
        error = capture["PartialCapture"]([Path("chief-dark.png")], output)
        self.assertIn("bytecode verification failed", str(error))
        self.assertIn("chief-dark", str(error))
        self.assertNotIn("private", str(error))

    def test_unknown_failure_is_redacted(self):
        self.assertEqual(capture["failure_kind"](b"private screen text"), "Capture test failed")


class CaptureIsolationTests(unittest.TestCase):
    def setUp(self):
        self.device = {"ro.boot.qemu": "1", "size": "720x1600", "system.accelerometer_rotation": "1"}
        # Intercept the subprocess boundary. Even a regression that drops the
        # selected executable or -s cannot reach a real device.
        fake = patch.object(subprocess, "run", side_effect=self.adb)
        self.commands = fake.start()
        self.addCleanup(fake.stop)

    def adb(self, argv, **options):
        self.assertEqual(argv[:4], [ADB, "-s", SERIAL, "shell"])
        cmd = argv[4:]
        reply = ""
        if cmd[0] == "getprop":
            reply = self.device.get(cmd[1], "")
        elif cmd[:2] == ["pm", "path"]:
            self.assertIn(cmd[2], ("dev.cmux.android", "dev.cmux.android.test"))
            reply = "package:/fake/base.apk"
        elif cmd == ["run-as", "dev.cmux.android", "id"]:
            reply = "uid=fixture"
        elif cmd[:3] == ["cmd", "uimode", "night"]:
            if len(cmd) == 4:
                self.device["night"] = cmd[3]
            reply = "Night mode: " + self.device.get("night", "no")
        elif cmd[0] == "wm":
            key = cmd[1]
            if len(cmd) == 2:
                physical = {"size": "1080x2400", "density": "420"}
                reply = f"Physical {key}: {physical[key]}"
                if key in self.device:
                    reply += f"\nOverride {key}: {self.device[key]}"
            elif cmd[2] == "reset":
                self.device.pop(key)
            else:
                self.device[key] = cmd[2]
        elif cmd[0] == "settings":
            key = ".".join(cmd[2:4])
            if cmd[1] == "get":
                reply = self.device.get(key, "null")
            elif cmd[1] == "delete":
                self.device.pop(key)
            elif cmd[1] == "put":
                self.device[key] = cmd[4]
            else:
                self.fail(f"Unexpected settings action {cmd}")
        else:
            self.fail(f"Unexpected adb call {cmd}")
        return subprocess.CompletedProcess(argv, 0, stdout=reply.encode())

    def test_physical_or_missing_serial_never_reaches_adb(self):
        for serial in ("", "physical123", "emulator-5578.other", "127.0.0.1:5555"):
            with self.subTest(serial=serial), self.assertRaisesRegex(RuntimeError, "emulator serial"):
                Emulator(serial, ADB)
        self.commands.assert_not_called()

    def test_emulator_name_without_qemu_cannot_reach_package_or_settings_commands(self):
        self.device["ro.boot.qemu"] = "0"
        with self.assertRaisesRegex(RuntimeError, "emulator serial"):
            Emulator(SERIAL, ADB)
        self.assertEqual(
            [call.args[0][4:] for call in self.commands.call_args_list],
            [["getprop", "ro.kernel.qemu"], ["getprop", "ro.boot.qemu"]],
        )

    def test_each_capture_runs_only_its_requested_junit_method(self):
        emulator = Emulator(SERIAL, ADB)
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory)
            item = dict(id="interaction-filter", action="workspaces-filter-menu", scene="workspaces")
            for method, run in [
                ("captureDemoScenes", lambda: emulator.batch({"chief": target / "chief-dark.png"}, "dark", "default", None)),
                ("captureInteraction", lambda: emulator.interaction(item, "light", target)),
            ]:
                with self.subTest(method=method), patch.object(emulator, "run", return_value=b"") as invoke:
                    with self.assertRaises(RuntimeError):
                        run()
                    command = invoke.call_args_list[0].args
                    self.assertEqual(command[:3], ("shell", "am", "instrument"))
                    self.assertEqual(command[command.index("class") + 1], f"dev.cmux.android.SceneCaptureTest#{method}")
                    self.assertEqual(command[-1], capture["RUNNER"])

    def test_multistep_arguments_survive_the_device_shell(self):
        emulator = Emulator(SERIAL, ADB)
        steps = [{"op": "tap_text", "value": "Files & Artifacts"}, {"op": "type_tag", "text": "'🧪' $(ignored)"}]
        item = dict(id="interaction-actions", steps=steps, scene="agent")
        with tempfile.TemporaryDirectory() as directory, patch.object(emulator, "run", return_value=b"") as invoke:
            with self.assertRaises(RuntimeError):
                emulator.interaction(item, "dark", Path(directory))
            command = invoke.call_args_list[0].args
            encoded = command[command.index("steps") + 1]
            self.assertRegex(encoded, "^[A-Za-z0-9+/]+=*$")
            self.assertEqual(json.loads(base64.b64decode(encoded)), steps)

    def test_appearance_is_restored_even_when_the_capture_fails(self):
        emulator = Emulator(SERIAL, ADB)
        for original in ("yes", "no", "auto"):
            self.device["night"] = original
            with self.assertRaises(KeyboardInterrupt):
                with emulator.appearance("dark"):
                    self.assertEqual(self.device["night"], "yes")
                    raise KeyboardInterrupt()
            self.assertEqual(self.device["night"], original)

    def test_unrestorable_night_mode_remains_untouched(self):
        emulator = Emulator(SERIAL, ADB)
        self.device["night"] = "custom"
        with self.assertRaisesRegex(RuntimeError, "restore"):
            with emulator.appearance("light"):
                self.fail("unexpected capture")
        self.assertEqual(self.device["night"], "custom")

    def test_failed_capture_restores_original_overrides_and_absent_settings(self):
        before = self.device.copy()
        emulator = Emulator(SERIAL, ADB)
        with self.assertRaisesRegex(RuntimeError, "fixture failure"):
            with emulator.configure("compact"):
                self.assertEqual(self.device["size"], "640x1280")
                self.assertEqual(self.device["density"], "320")
                self.assertEqual(self.device["system.accelerometer_rotation"], "0")
                self.assertEqual(self.device["system.user_rotation"], "0")
                raise RuntimeError("fixture failure")
        self.assertEqual(self.device, before)


if __name__ == "__main__":
    unittest.main()
