"""Offline switch-tool tests using fake pinned Target objects."""
from __future__ import annotations

import importlib.util
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_android_switch", SCRIPTS / "switch.py")
assert spec is not None and spec.loader is not None
MODULE = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = MODULE
spec.loader.exec_module(MODULE)
Problem = MODULE.Problem


class FakeTarget:
    def __init__(self, serial: str, *, emulator: bool, scope: str = "demo", user: str = "0", label: str | None = None):
        self.serial = serial
        self.emulator = emulator
        self.scope = scope
        self.user = user
        self._label = label
        self.calls = []
        self.values = {
            "tabs.history": "dock",
            "features.feed": "off",
            "billing.enabled": "off",
        }

    @property
    def label(self):
        return self.serial if self.emulator else (self._label or "usb-0123456789")

    def check(self):
        self.calls.append(("check",))
        return {"model": "Fixture", "kind": "emulator" if self.emulator else "USB"}

    def current_user(self):
        self.calls.append(("current-user",))
        return self.user

    def shell(self, *command, timeout=45):
        self.calls.append(("shell", *command, timeout))
        if command[0:1] == ("run-as",) and command[-2:] == ("id", "-u"):
            return "10160"
        if command[:2] != ("am", "broadcast"):
            raise RuntimeError("fixture remote output must never escape")
        fields = {}
        values = list(command)
        for index, token in enumerate(values[:-1]):
            if token == "--es":
                fields[values[index + 1]] = values[index + 2]
        operation = fields["command"]
        name = fields.get("name")
        if self.scope == "live" and name == "billing.enabled":
            return "Broadcast completed: result=0"
        available = {key: value for key, value in self.values.items()
                     if self.scope == "demo" or key != "billing.enabled"}
        if operation == "set":
            available[name] = fields["value"]
            self.values[name] = fields["value"]
        elif operation == "reset":
            self.values[name] = "dock" if name == "tabs.history" else "off"
            available[name] = self.values[name]
        elif operation == "reset-all":
            self.values.update({"tabs.history": "dock", "features.feed": "off", "billing.enabled": "off"})
            available = {key: value for key, value in self.values.items()
                         if self.scope == "demo" or key != "billing.enabled"}
        elif operation not in ("list", "get"):
            return "Broadcast completed: result=0"
        pairs = [f"{key}={value}" for key, value in available.items() if name is None or key == name]
        return f'Broadcast completed: result=-1, data="cmux.switch.v1:{self.scope}:{",".join(pairs)}"'


class SwitchTests(unittest.TestCase):
    def setUp(self):
        self.switches = MODULE.catalog()
        self.emulator = FakeTarget("emulator-5554", emulator=True)
        self.usb = FakeTarget("PHONE-PRIVATE", emulator=False)
        self.usb2 = FakeTarget("PHONE-PRIVATE-2", emulator=False, label="usb-abcdef0123")
        for target in (self.emulator, self.usb, self.usb2):
            target.values.update({name: entry.default for name, entry in self.switches.items()})
        self.devices = [self.emulator, self.usb, self.usb2]

    def args(self, *argv):
        return MODULE.arguments(self.switches, list(argv))

    def selected(self, args):
        with patch.object(MODULE, "targets", return_value=self.devices):
            return MODULE._target_list(args)

    def test_explicit_sim_device_and_all_usb_selection(self):
        self.assertEqual(self.selected(self.args("--sim", "emulator-5554", "list")), [self.emulator])
        self.assertEqual(self.selected(self.args("--device", "usb-0123456789", "list")), [self.usb])
        self.assertEqual(self.selected(self.args("--device", "usb-0123456789", "--device", "usb-abcdef0123", "list")),
                         [self.usb, self.usb2])
        self.assertEqual(self.selected(self.args("--serial", "usb-0123456789", "--serial", "usb-abcdef0123", "list")),
                         [self.usb, self.usb2])
        self.assertEqual(self.selected(self.args("--all-usb", "list")), [self.usb, self.usb2])
        self.assertEqual(self.emulator.calls[0], ("check",))
        self.assertEqual(self.usb.calls[0], ("check",))
        self.assertIn(("current-user",), self.usb.calls)

    def test_selection_requires_explicit_local_target_and_primary_user(self):
        for argv in (("list",), ("--sim", "PHONE-PRIVATE", "list"),
                     ("--device", "emulator-5554", "list"),
                     ("--all-usb", "--serial", "emulator-5554", "list"),
                     ("--sim", "emulator-5554", "--sim", "emulator-5556", "list"),
                     ("--device", "usb-0123456789", "--sim", "emulator-5554", "list"),
                     ("--serial", "PHONE-PRIVATE", "--serial", "PHONE-PRIVATE-2", "list")):
            with self.subTest(argv=argv), self.assertRaises((ValueError, Problem)):
                self.args(*argv)
        self.usb.user = "10"
        with self.assertRaisesRegex(Problem, "primary Android user"):
            self.selected(self.args("--device", "usb-0123456789", "list"))
        self.assertFalse(any(call[0] == "shell" for call in self.usb.calls))

    def test_tag_is_pinned_for_each_explicit_target(self):
        args = self.args("--tag", "review-7", "--device", "usb-0123456789", "list")
        MODULE.request(args, self.switches, self.usb)
        run_as = [call for call in self.usb.calls if call[0] == "shell" and call[1:3] == ("run-as", "dev.cmux.android.treview_7")]
        self.assertTrue(run_as)

    def test_multi_target_receipt_masks_usb_identifiers(self):
        output = StringIO()
        with patch.object(MODULE, "targets", return_value=self.devices), patch.object(
                sys, "argv", ["switch.sh", "--all-usb", "list"]), redirect_stdout(output):
            MODULE.main()
        text = output.getvalue()
        self.assertIn("usb-0123456789:", text)
        self.assertIn("usb-abcdef0123:", text)
        self.assertNotIn("PHONE-PRIVATE", text)
        self.assertNotIn("PHONE-PRIVATE-2", text)

    def test_request_uses_run_as_and_pinned_target_without_raw_serial(self):
        args = self.args("--sim", "emulator-5554", "set", "tabs.history", "hold")
        values = MODULE.request(args, self.switches, self.emulator)
        self.assertEqual(values["tabs.history"], "hold")
        broadcasts = [call for call in self.emulator.calls if call[0] == "shell" and call[1] == "am"]
        self.assertEqual(len(broadcasts), 2)
        self.assertIn("get", broadcasts[1])
        self.assertNotIn("PHONE-PRIVATE", str(self.emulator.calls))

    def test_reset_all_read_after_write_preserves_scope(self):
        self.usb.scope = "live"
        self.usb.values["tabs.history"] = "hold"
        args = self.args("--device", "usb-0123456789", "reset")
        values = MODULE.request(args, self.switches, self.usb)
        self.assertNotIn("billing.enabled", values)
        self.assertEqual(values["tabs.history"], "dock")
        broadcasts = [call for call in self.usb.calls if call[0] == "shell" and call[1] == "am"]
        self.assertEqual(len(broadcasts), 2)
        self.assertIn("list", broadcasts[1])

    def test_read_after_write_scope_or_value_change_fails_closed(self):
        args = self.args("--sim", "emulator-5554", "set", "tabs.history", "hold")
        original = self.emulator.shell
        count = 0

        def changed_scope(*command, **kwargs):
            nonlocal count
            count += 1
            reply = original(*command, **kwargs)
            if count > 2 and "cmux.switch.v1:demo:" in reply:
                return reply.replace("cmux.switch.v1:demo:", "cmux.switch.v1:live:")
            return reply

        self.emulator.shell = changed_scope
        with self.assertRaisesRegex(Problem, "read-after-write"):
            MODULE.request(args, self.switches, self.emulator)

    def test_malformed_and_remote_failures_are_sanitized(self):
        args = self.args("--sim", "emulator-5554", "list")
        self.emulator.shell = lambda *command, **kwargs: (_ for _ in ()).throw(RuntimeError("secret serial"))
        with self.assertRaisesRegex(Problem, "selected device") as caught:
            MODULE.request(args, self.switches, self.emulator)
        self.assertNotIn("secret serial", str(caught.exception))

        self.emulator = FakeTarget("emulator-5554", emulator=True)
        def malformed(*command, **kwargs):
            if command[:3] == ("run-as", "dev.cmux.android", "id"):
                return "10160"
            return 'Broadcast completed: result=-1, data="cmux.switch.v1:demo:unknown=on"'
        self.emulator.shell = malformed
        with self.assertRaisesRegex(Problem, "Invalid switch reply"):
            MODULE.request(args, self.switches, self.emulator)

    def test_catalog_does_not_select_or_touch_a_target(self):
        args = self.args("catalog")
        self.assertEqual(args.command, "catalog")
        for selector in (("--serial", "emulator-5554"), ("--sim", "emulator-5554"),
                         ("--device", "usb-0123456789"), ("--all-usb",)):
            with self.subTest(selector=selector), self.assertRaisesRegex(ValueError, "catalog"):
                self.args(*selector, "catalog")
        with patch.object(MODULE, "targets", side_effect=AssertionError("must not select")):
            self.assertIn("tabs.history", MODULE.catalog())


if __name__ == "__main__":
    unittest.main()
