"""Exercise the isolated Android/Rust test driver without contacting adb."""
import argparse
import json
import runpy
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

DRIVER = runpy.run_path(str(Path(__file__).with_name("verify-local-link.py")))
package_for = DRIVER["package_for"]


class LocalLinkTests(unittest.TestCase):
    def setUp(self):
        self.args = argparse.Namespace(adb="/test/adb", avd="fixture", serial="emulator-5558")
        self.expected_app = package_for(None)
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
        elif command == ["shell", "run-as", self.expected_app, "id"]:
            response = "test"
        elif command == ["reverse", "--no-rebind", "tcp:0", "tcp:7654"]:
            response = "7728"
        elif command == ["reverse", "--remove", "tcp:7728"]:
            response = ""
        else:
            self.assertEqual(command[:3], ["shell", "am", "instrument"])
            response = self.output
        return subprocess.CompletedProcess(argv, 0, stdout=response.encode())

    def test_adb_failures_report_only_the_stage_and_exit_code(self):
        for args, label in [
            (("shell", "am", "instrument", "sensitive"), "instrumentation"),
            (("reverse", "--remove", "sensitive"), "reverse cleanup"),
            (("sensitive",), "operation"),
        ]:
            refusal = subprocess.CompletedProcess(args, 1, stdout=b"sensitive", stderr=b"sensitive")
            with patch.object(subprocess, "run", return_value=refusal), self.assertRaises(RuntimeError) as caught:
                DRIVER["adb"](self.args, *args)
            self.assertEqual(str(caught.exception), f"ADB {label} failed (exit 1)")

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

    def test_tag_uses_isolated_packages_but_keeps_activity_namespace(self):
        self.expected_app = package_for("review-7")
        self.args.app = self.expected_app
        DRIVER["verify_emulator"](self.args)
        DRIVER["exercise"](self.args, "test", "fixture", 7654)
        instrument = self.commands[-2]
        self.assertEqual(instrument[instrument.index("class") + 1],
                         "dev.cmux.android.LocalMacLinkDeviceTest#packagedLinkReachesLocalHost")
        self.assertEqual(instrument[-1], f"{self.expected_app}.test/androidx.test.runner.AndroidJUnitRunner")

    def test_tag_validation_rejects_shell_metacharacters_and_reserved_names(self):
        for tag in ("", "-review", "review-", "review--7", "review/7", "review $(id)",
                    "default", "dev", "demo", "prod", "android-parity", "a" * 65):
            with self.subTest(tag=tag):
                with self.assertRaises(ValueError):
                    package_for(tag)

    def test_failed_cleanup_checks_only_the_assigned_mapping(self):
        for listing, attempts in [("", 2), ("emulator tcp:7728 tcp:7654", 3), ("tcp:7728 tcp:7654", 3)]:
            with patch.object(subprocess, "run", side_effect=[
                subprocess.CompletedProcess([], 1),
                subprocess.CompletedProcess([], 0, stdout=listing.encode()),
                subprocess.CompletedProcess([], 0, stdout=b""),
            ]) as device:
                DRIVER["remove_reverse"](self.args, "7728", 7654)
                self.assertEqual(attempts, device.call_count)
                self.assertEqual(["reverse", "--list"], device.call_args_list[1].args[0][3:])
                if attempts == 3:
                    self.assertEqual(["reverse", "--remove", "tcp:7728"], device.call_args.args[0][3:])

    def test_reassigned_port_is_left_alone(self):
        with patch.object(subprocess, "run", side_effect=[
            subprocess.CompletedProcess([], 1),
            subprocess.CompletedProcess([], 0, stdout=b"emulator tcp:7728 tcp:8888"),
        ]) as device, self.assertRaisesRegex(RuntimeError, "mapping changed"):
            DRIVER["remove_reverse"](self.args, "7728", 7654)
        self.assertEqual(2, device.call_count)

    def test_missing_or_skipped_stage_fails_and_releases_mapping(self):
        self.output = self.output.replace("linkStage=identify", "missing")
        with self.assertRaisesRegex(RuntimeError, "verification failed"):
            DRIVER["exercise"](self.args, "test", "fixture", 7654)
        self.assertEqual(self.commands[-1], ["reverse", "--remove", "tcp:7728"])




class PairingControlTests(unittest.TestCase):
    phone = "fixture-uuid"
    request = {"type": "pair_request", "phone_device_id": phone,
               "identity_key": "04" + "ab" * 64, "approval_key": "04" + "cd" * 64}

    def exchange(self, frames, request=None, before=False, success=True, reconnect=False):
        self.sent = []
        event = ("host", json.dumps(self.request if request is None else request))
        def lines():
            for stage in frames:
                if before and stage == "held":
                    yield event
                yield "android", "INSTRUMENTATION_STATUS: pairStage=" + stage
                if not before and stage == "held":
                    yield event
            if success:
                yield "android", "OK (1 test)"
            yield "android", "INSTRUMENTATION_CODE: -1"
        DRIVER["pairing_steps"](lines(), self.sent.append, self.phone, reconnect=reconnect)

    def test_prompt_and_approval_bind_the_exact_same_phone_and_keys(self):
        for before in (False, True):
            self.exchange(["connect", "held", "asked", "paired", "closed"], before=before)
            ask, approve = self.sent
            self.assertEqual("pair_asking", ask["type"])
            self.assertEqual("devices", approve["type"])
            self.assertEqual(ask["requests"], approve["devices"])
            self.assertEqual(approve["devices"], [{"id": self.phone, "kind": "phone",
                             "identity_key": self.request["identity_key"],
                             "approval_key": self.request["approval_key"]}])

    def test_other_phone_malformed_key_and_machine_are_never_trusted(self):
        for change in ({"phone_device_id": "unexpected"}, {"identity_key": "04"},
                       {"approval_key": None}, {"kind": "mac"}):
            with self.assertRaisesRegex(RuntimeError, "Unexpected pairing"):
                self.exchange(["connect", "held"], request=self.request | change)
            self.assertEqual([], self.sent)

    def test_no_approval_if_android_did_not_receive_the_prompt(self):
        with self.assertRaisesRegex(RuntimeError, "Unexpected Android"):
            self.exchange(["connect", "held", "paired", "closed"])
        self.assertEqual(["pair_asking"], [x["type"] for x in self.sent])

    def test_reconnect_needs_all_three_challenges_and_cleanup_but_only_one_approval(self):
        stages = ["connect", "held", "asked", "paired", "closed",
                  "reconnect-connect", "reconnect-paired", "reconnect-closed",
                  "wrong-connect", "wrong-refused", "wrong-closed", "removed"]
        self.exchange(stages, reconnect=True)
        self.assertEqual(["pair_asking", "devices"], [event["type"] for event in self.sent])
        for missing in range(5, len(stages)):
            with self.assertRaises(RuntimeError):
                self.exchange(stages[:missing] + stages[missing + 1:], reconnect=True)

    def test_junit_failure_after_close_is_not_a_pass(self):
        with self.assertRaisesRegex(RuntimeError, "did not pass"):
            self.exchange(["connect", "held", "asked", "paired", "closed"], success=False)


if __name__ == "__main__":
    unittest.main()
