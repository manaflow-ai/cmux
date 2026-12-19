"""Check the platform measurement's control flow without requesting credentials."""
import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch


class PlatformHandoffTest(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).with_name("passkeys-roaming-e2e.py")
        spec = importlib.util.spec_from_file_location("roaming", path)
        self.app = importlib.util.module_from_spec(spec)
        with patch.object(sys, "argv", [str(path), "--socket", "unused", "--platform"]):
            spec.loader.exec_module(self.app)
        self.app.load_site = Mock(return_value=True)
        self.probe = {"secure": True, "uvpa": True, "chromium": True, "origin": "https://webauthn.io"}
        self.app.js = Mock(side_effect=[None, self.probe])
        self.app.fill = Mock(return_value="platform")
        self.app.row = Mock()
        self.app.rpc = Mock()

    def test_handoff_then_read_only_site_confirmation(self):
        self.assertEqual(self.app.opts.transports, "")
        self.assertTrue(self.app.opts.no_dialogs)
        self.app.rpc.side_effect = [
            {"status": "pending"}, {"waited": True},
            {"status": "triggered"}, {"waited": True},
            {"url": "https://webauthn.io/profile"},
        ]
        self.assertEqual(self.app.platform_ceremony("tab_a")[0], "PASS")
        calls = self.app.rpc.call_args_list
        self.assertEqual([c.args[0] for c in calls], [
            "browser.page.passkey", "browser.page.wait", "browser.page.passkey",
            "browser.page.wait", "browser.page.state",
        ])
        self.assertEqual([c.args[1].get("selector") for c in calls[:3]],
                         ["#register-button", ".alert.alert-success", "#login-button"])
        self.assertEqual(calls[3].args[1]["url_contains"], "/profile")
        self.assertEqual(self.app.js.call_count, 2)

    def test_unavailable_platform_stops_before_registration(self):
        self.probe["uvpa"] = False
        self.assertEqual(self.app.platform_ceremony("tab_a")[0], "FAIL")
        self.app.fill.assert_not_called()
        self.app.rpc.assert_not_called()

    def test_wrong_browser_or_page_stops_before_registration(self):
        for name, value in (("chromium", False), ("origin", "https://example.org"), ("secure", False)):
            with self.subTest(name=name):
                self.app.js.side_effect = [None, {**self.probe, name: value}]
                self.assertEqual(self.app.platform_ceremony("tab_a")[0], "FAIL")
                self.app.fill.assert_not_called()
                self.app.rpc.assert_not_called()

    def test_prompt_alone_does_not_prove_registration(self):
        self.app.rpc.side_effect = [{"status": "triggered"}, {"error": "timeout"}]
        self.assertEqual(self.app.platform_ceremony("tab_a")[0], "FAIL")
        self.assertEqual(self.app.rpc.call_count, 2)

    def test_rejected_handoff_stops_without_clicking(self):
        self.app.rpc.return_value = {"error": "unavailable"}
        self.assertEqual(self.app.platform_ceremony("tab_a")[0], "FAIL")
        self.assertEqual(self.app.rpc.call_count, 1)

    def test_wrong_origin_is_not_sign_in(self):
        self.app.rpc.side_effect = [
            {"status": "triggered"}, {"waited": True},
            {"status": "triggered"}, {"waited": True},
            {"url": "https://example.org/profile"},
        ]
        self.assertEqual(self.app.platform_ceremony("tab_a")[0], "FAIL")


if __name__ == "__main__":
    unittest.main()
