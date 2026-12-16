"""Exercise the isolated Android/Rust test driver without contacting adb."""
import argparse
import runpy
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

DRIVER = runpy.run_path(str(Path(__file__).with_name("verify-local-link.py")))


class LocalLinkTests(unittest.TestCase):
    def setUp(self):
        self.args = argparse.Namespace(adb="/test/adb", avd="fixture", serial="emulator-5558")
        self.commands = []
        self.output = "\n".join(
            f"INSTRUMENTATION_STATUS: linkStage={s}" for s in DRIVER["STAGES"]
        ) + "\nOK (1 test)\nINSTRUMENTATION_CODE: -1\n"
        fake = patch.object(subprocess, "run", side_effect=self.adb)
        self.addCleanup(fake.stop)
        fake.start()

    def adb(self, argv, **options):
        self.assertEqual(argv[:3], [self.args.adb, "-s", self.args.serial])
        command = argv[3:]
        self.commands.append(command)
        if command == ["shell", "getprop", "ro.kernel.qemu"]:
            response = "1"
        elif command == ["emu", "avd", "name"]:
            response = "fixture\nOK"
        elif command[:3] == ["shell", "pm", "path"]:
            response = "package:/fixture/app.apk"
        elif command == ["shell", "run-as", "dev.cmux.android", "id"]:
            response = "test"
        elif command == ["reverse", "--no-rebind", "tcp:0", "tcp:7654"]:
            response = "7728"
        elif command == ["reverse", "--remove", "tcp:7728"]:
            response = ""
        else:
            self.assertEqual(command[:3], ["shell", "am", "instrument"])
            response = self.output
        return subprocess.CompletedProcess(argv, 0, stdout=response.encode())

    def test_non_emulator_serial_never_reaches_adb(self):
        self.args.serial = "not-an-emulator"
        with self.assertRaisesRegex(RuntimeError, "dedicated emulator"):
            DRIVER["verify_emulator"](self.args)
        self.assertEqual(self.commands, [])

    def test_wrong_virtual_device_is_left_untouched(self):
        self.args.avd = "another"
        with self.assertRaisesRegex(RuntimeError, "AVD"):
            DRIVER["verify_emulator"](self.args)
        self.assertEqual(self.commands[-1], ["emu", "avd", "name"])

    def test_uses_assigned_port_and_removes_only_that_mapping(self):
        DRIVER["verify_emulator"](self.args)
        DRIVER["exercise"](self.args, "test", "fixture", 7654)
        self.assertIn("7728", self.commands[-2])
        self.assertEqual(self.commands[-1], ["reverse", "--remove", "tcp:7728"])

    def test_missing_or_skipped_stage_fails_and_releases_mapping(self):
        self.output = self.output.replace("linkStage=identify", "missing")
        with self.assertRaisesRegex(RuntimeError, "verification failed"):
            DRIVER["exercise"](self.args, "test", "fixture", 7654)
        self.assertEqual(self.commands[-1], ["reverse", "--remove", "tcp:7728"])


if __name__ == "__main__":
    unittest.main()
