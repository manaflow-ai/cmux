"""Exercise artifact selection and verdicts with a local ZIP and stub macOS tools."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rosetta_rc_smoke as rc  # noqa: E402


class RosettaSmokeTest(unittest.TestCase):
    def stub(self, obj, name, value):
        p = patch.object(obj, name, return_value=value)
        self.addCleanup(p.stop)
        return p.start()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.archive = self.root / "rc.zip"
        with zipfile.ZipFile(self.archive, "w") as z:
            z.writestr(rc.DMG, b"signed")
            z.writestr("cmux-rc-macos-x86_64.dmg", b"wrong")
        for p in (patch.dict(os.environ, GITHUB_ACTIONS="true", GITHUB_REPOSITORY="manaflow-ai/cmux"),
                  patch.object(rc.sys, "platform", "darwin"),
                  patch.object(rc, "ZIP_SHA", hashlib.sha256(self.archive.read_bytes()).hexdigest()),
                  patch.object(rc, "DMG_SHA", hashlib.sha256(b"signed").hexdigest())):
            p.start()
            self.addCleanup(p.stop)
        self.stub(rc.platform, "machine", "arm64")
        self.stub(rc.smoke, "signing_keychains_present", [])
        self.stub(rc.smoke, "gui_session_problem", None)
        self.stub(rc.smoke, "live_copies", [])
        self.stub(rc.smoke, "bundle_info", ("com.cmuxterm.app.rc", "cmux"))
        self.copy = self.stub(rc.smoke, "copy_app_from_dmg", self.root / "cmux RC.app")
        self.stub(rc.smoke, "forget_apps", [])
        self.probe = self.stub(rc.subprocess, "run", rc.subprocess.CompletedProcess([], 0, "1\n"))
        self.slices = self.stub(rc.subprocess, "check_output", "x86_64\n")
        self.launch = self.stub(rc.smoke, "main", rc.smoke.PASS)

    def check(self, status, verdict):
        out = self.root / "out"
        with patch("builtins.print"):
            self.assertEqual(rc.main([str(self.archive), "--out", str(out)]), status)
        receipt = json.loads((out / "rosetta.json").read_text())
        self.assertEqual(receipt["verdict"], verdict)
        self.assertEqual(receipt["target"], "x86_64 via Rosetta on arm64")
        self.assertEqual(receipt.get("execution"), "translated" if status == 0 else None)

    def test_preflight_uses_no_artifact(self):
        self.assertEqual(rc.main(["--preflight"]), 0)
        self.probe.assert_called_once()
        self.copy.assert_not_called()
        self.launch.assert_not_called()

    def test_thin_app(self):
        self.check(0, "pass")
        self.launch.assert_called_once_with(["--app", str(self.copy.return_value), "--seconds", "30",
                                             "--out", str(self.root / "out")])

    def test_no_translation(self):
        self.probe.return_value.stdout = "0"
        self.check(3, "cannot-run")
        self.copy.assert_not_called()
        self.launch.assert_not_called()

    def test_no_gui(self):
        rc.smoke.gui_session_problem.return_value = "no GUI"
        self.check(3, "cannot-run")
        self.copy.assert_not_called()

    def test_signing_keychain(self):
        rc.smoke.signing_keychains_present.return_value = ["signing"]
        self.check(3, "cannot-run")
        self.copy.assert_not_called()

    def test_busy_rc(self):
        rc.smoke.live_copies.return_value = [{"pid": 300}]
        self.check(3, "cannot-run")
        self.launch.assert_not_called()

    def test_changed_zip(self):
        self.archive.write_bytes(b"changed")
        self.check(1, "fail")
        self.copy.assert_not_called()

    def test_changed_dmg(self):
        with patch.object(rc, "DMG_SHA", "0" * 64):
            self.check(1, "fail")
        self.copy.assert_not_called()

    def test_universal_cannot_pass_as_intel(self):
        self.slices.return_value = "x86_64 arm64"
        self.check(1, "fail")
        self.launch.assert_not_called()

    def test_app_failure_propagates(self):
        self.launch.return_value = rc.smoke.FAIL
        self.check(1, "fail")


if __name__ == "__main__":
    unittest.main()
