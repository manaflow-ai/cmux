#!/usr/bin/env python3
"""A Chromium launch receipt distinguishes a real keychain lookup from a mock-keychain start."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("launch_ready_cef", Path(__file__).parents[1] / "launch-ready-cef.py")
cef = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cef)


class CefReceiptTest(unittest.TestCase):
    def test_real_start_preserves_the_in_process_marks(self):
        log = "\n".join(json.dumps(event) for event in (
            {"eventMessage": "keychain item: ownItemExists"},
            {"eventMessage": "CEF ready trigger=tab load=0.02 seconds initialize=0.01 seconds",
             "timestamp": "1970-01-01 00:00:02.500000+0000"},
        ))
        row = cef.add_marks({"start_epoch_ms": 2000, "marks": {"cef.initialize_start": 480}}, log)
        self.assertTrue(row["cef_started"])
        self.assertEqual(row["cef_keychain_outcome"], "ownItemExists")
        self.assertEqual(row["marks"]["cef.initialize_start"], 480)
        self.assertEqual(row["marks"]["cef.ready"], 500)

    def test_mock_start_has_no_keychain_outcome(self):
        log = json.dumps({"eventMessage": "CEF ready trigger=tab", "timestamp": "1970-01-01 00:00:02.500000+0000"})
        row = cef.add_marks({"start_epoch_ms": 2000}, log)
        self.assertTrue(row["cef_started"])
        self.assertNotIn("cef_keychain_outcome", row)


class BenchKeychainTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = str(Path(temp.name).resolve())
        self.keychain = Path(self.home) / "Library" / "Keychains" / "login.keychain-db"
        self.provision = Mock()
        smoke = SimpleNamespace(login_keychain=self.provision, CannotRun=RuntimeError)
        smoke_patch = patch.dict(sys.modules, {"fresh_home_launch_smoke": smoke})
        smoke_patch.start()
        self.addCleanup(smoke_patch.stop)
        security_patch = patch.object(cef.subprocess, "run")
        self.security = security_patch.start()
        self.addCleanup(security_patch.stop)
        self.security.return_value = subprocess.CompletedProcess([], 0, f'"{self.keychain}"\n')

    def test_setup_and_verify_use_the_arm_home(self):
        self.assertEqual(cef.bench_keychain("setup", self.home), 0)
        self.provision.assert_called_once()
        self.assertEqual(self.provision.call_args.args[0]["HOME"], self.home)
        self.assertEqual(cef.bench_keychain("verify", self.home, "com.cmuxterm.launch-ready.base"), 0)
        for call in self.security.call_args_list:
            self.assertEqual(call.kwargs["env"]["HOME"], self.home)
            self.assertEqual(call.kwargs["env"]["CFFIXED_USER_HOME"], self.home)
        self.assertEqual(self.security.call_args.args[0], [
            "/usr/bin/security", "find-generic-password", "-s", "cmux Safe Storage",
            "-a", "com.cmuxterm.launch-ready.base", str(self.keychain),
        ])

    def test_verify_refuses_a_foreign_search_list(self):
        self.security.side_effect = [
            subprocess.CompletedProcess([], 0, f'"{self.keychain}"\n'),
            subprocess.CompletedProcess([], 0, '"/Users/other/Library/Keychains/login.keychain-db"\n'),
        ]
        self.assertEqual(cef.bench_keychain("verify", self.home, "com.cmuxterm.launch-ready.base"), 1)
        self.assertEqual(self.security.call_count, 2)
        self.provision.assert_not_called()


if __name__ == "__main__":
    unittest.main()
