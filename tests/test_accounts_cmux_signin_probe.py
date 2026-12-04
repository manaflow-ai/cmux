#!/usr/bin/env python3
"""The cmux sign-in walk (accounts probe flow=cmux-sign-in): the launcher's arguments reach the probe, and a secret
is typed only on a cmux HTTPS origin."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


PROBE = load("accounts_cmux_signin_probe", "scripts/measure/accounts-cmux-signin-probe.py")
LAUNCH = load("accounts_nightly_launch_signin", "scripts/measure/accounts-nightly-launch.py")


def omnibar(url):
    return [{"role": "group", "id": "bar", "identifier": PROBE.base.OMNIBAR,
             "children": [{"role": "text_field", "id": "f", "value": url}]}]


class CmuxSignInProbeTests(unittest.TestCase):
    def test_each_phase_command_is_accepted_and_runs_its_phase(self):
        for phase in ("first", "relaunch"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as folder:
                command = LAUNCH.probe_command(Path(folder), 123, "/tmp/private.sock", folder, None, phase)
                self.assertTrue(command[1].endswith("accounts-cmux-signin-probe.py"))
                ran = []
                def first(self):
                    ran.append("first"); self.record("first", "ok")
                def relaunch(self):
                    ran.append("relaunch"); self.record("relaunch", "ok")
                with mock.patch.object(PROBE.SignInProbe, "first", first), \
                        mock.patch.object(PROBE.SignInProbe, "relaunch", relaunch), \
                        mock.patch.object(PROBE.base, "ComputerUse"), \
                        mock.patch("plistlib.load", return_value={}), \
                        mock.patch("builtins.open", mock.mock_open()), mock.patch("builtins.print"):
                    PROBE.main(command[2:])
                self.assertEqual(ran, [phase])

    def test_github_flow_command_is_unchanged(self):
        command = LAUNCH.probe_command(Path("/a"), 1, "/s", "/o", "nightly")
        self.assertTrue(command[1].endswith("accounts-nightly-probe.py"))
        self.assertNotIn("--phase", command)

    def test_secret_goes_only_to_a_cmux_https_origin(self):
        for url in ("https://cmux.com/handler/sign-in", "https://www.cmux.com/x", "https://auth.cmux.dev/sign-in"):
            with self.subTest(url=url):
                self.assertIsNotNone(PROBE.cmux_origin(list(PROBE.base.flatten(omnibar(url)[0]))))
        for url in ("https://cmux.com.evil.example/", "https://evilcmux.com/", "https://user@cmux.com/",
                    "https://cmux.com:8443/"):
            with self.subTest(url=url), self.assertRaises(PROBE.ProbeError):
                PROBE.cmux_origin(list(PROBE.base.flatten(omnibar(url)[0])))


if __name__ == "__main__":
    unittest.main()
