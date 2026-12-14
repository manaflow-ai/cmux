"""The Cloud MVP readback gives its side copy a keychain of its own in a fleet step's HOME.

Run 46226940184 (NIGHTLY 4621784168701) failed "no Runs On control": a fleet step runs with its own empty HOME, so the
copy had no default keychain, its install key's no-UI Keychain add answered -25308 and the Cloud machine list failed
credential.mint_failed. prepare now sets up cmux_next_pair_e2e.RigKeychain before the first launch, and keychain-end
puts it back.
"""
from __future__ import annotations

import importlib.util
import json
import os
import plistlib
import pwd
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "measure" / "cloud-mvp-nightly-readback.py"


def load():
    spec = importlib.util.spec_from_file_location("cloud_mvp_readback_under_test", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FakeKeychain:
    made: list = []

    def __init__(self, app, bundle=None, label=None):
        FakeKeychain.made.append((app, bundle, label))
        self.calls = []

    def start(self):
        FakeKeychain.made.append("start")
        return "the rig's own"

    def end(self):
        FakeKeychain.made.append("end")
        return True


def fake_e2e():
    module = types.ModuleType("cmux_next_pair_e2e")
    module.RigKeychain = FakeKeychain
    module.signin_session = lambda: None  # signed out: prepare stops after the keychain
    return module


class ReadbackKeychainTest(unittest.TestCase):
    def setUp(self):
        FakeKeychain.made = []
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.app = base / "side" / "cloudmvp" / "cmux cloud mvp.app"
        (self.app / "Contents").mkdir(parents=True)
        with open(self.app / "Contents" / "Info.plist", "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.side-cloudmvp-1",
                           "CFBundleExecutable": "cmux"}, handle)
        self.step_home = base / "home"
        self.step_home.mkdir()
        self.module = load()
        patcher = mock.patch.dict(sys.modules, {"cmux_next_pair_e2e": fake_e2e()})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.addCleanup(self.tmp.cleanup)

    def prepare(self, home):
        with mock.patch.dict(os.environ, {"HOME": str(home)}):
            return self.module.prepare(self.app, Path(self.tmp.name) / "config", Path(self.tmp.name) / "out")

    def test_a_step_home_gets_the_copys_own_keychain_before_launch(self):
        (Path(self.tmp.name) / "out").mkdir()
        self.assertEqual(self.prepare(self.step_home), 0)
        self.assertEqual(FakeKeychain.made, [(str(self.app), "com.cmuxterm.app.nightly.side-cloudmvp-1", "cloudmvp"),
                                             "start"])

    def test_the_accounts_own_home_keeps_the_accounts_keychains(self):
        (Path(self.tmp.name) / "out").mkdir()
        self.assertEqual(self.prepare(pwd.getpwuid(os.getuid()).pw_dir), 0)
        self.assertEqual(FakeKeychain.made, [])

    def staged_home(self, ls_env, *, account):
        with open(self.app / "Contents" / "Info.plist", "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.side-cloudmvp-1",
                           "CFBundleExecutable": "cmux", "LSEnvironment": ls_env}, handle)
        session = {"email": "agent@example.com", "project": "project-1", "refresh_token": "refresh"}
        fake = sys.modules["cmux_next_pair_e2e"]
        calls = []
        fake.signin_session = lambda: session
        fake.mac_token_store = lambda app, bundle, exe, env, project, home: calls.append(home) or str(Path(home) / "credentials.json")
        fake.write_mac_session = lambda path, token: Path(path).write_text(json.dumps({"refreshToken": token}))
        (Path(self.tmp.name) / "out").mkdir()
        entry = types.SimpleNamespace(pw_dir=str(account))
        with mock.patch.object(self.module.pwd, "getpwuid", lambda uid: entry), \
                mock.patch.dict(os.environ, {"HOME": str(self.step_home)}):
            os.environ.pop("CFFIXED_USER_HOME", None)
            self.assertEqual(self.module.prepare(self.app, Path(self.tmp.name) / "config", Path(self.tmp.name) / "out"), 0)
        self.assertEqual((Path(self.tmp.name) / "out" / "token-store-path").read_text().strip(),
                         str(Path(calls[0]) / "credentials.json"))
        return calls

    def test_session_is_staged_in_the_apps_foundation_home_not_the_step_home(self):
        # A fleet step's HOME (and a copy's LSEnvironment HOME) is not where the app reads its token store:
        # FileManager.homeDirectoryForCurrentUser ignores HOME (it follows CFFIXED_USER_HOME, else the account's
        # home). Run 49082263651 staged it in the step HOME and both copies came up signed_in false, no device hub.
        account = Path(self.tmp.name) / "account"
        account.mkdir()
        self.assertEqual(self.staged_home({"HOME": str(Path(self.tmp.name) / "side-home")}, account=account),
                         [str(account)])

    def test_session_follows_cfixed_user_home_when_the_copy_has_one(self):
        fixed = Path(self.tmp.name) / "fixed-home"
        fixed.mkdir()
        account = Path(self.tmp.name) / "account"
        account.mkdir()
        self.assertEqual(self.staged_home({"CFFIXED_USER_HOME": str(fixed)}, account=account), [str(fixed)])

    def test_a_keychain_that_cannot_be_set_up_is_the_rigs_failure(self):
        (Path(self.tmp.name) / "out").mkdir()

        def refuse(self):
            raise SystemExit("security create-keychain failed (1)")

        with mock.patch.object(FakeKeychain, "start", refuse):
            self.assertEqual(self.prepare(self.step_home), 3)

    def test_keychain_end_puts_it_back_and_no_copy_is_a_no_op(self):
        self.assertEqual(self.module.keychain_end(self.app), 0)
        self.assertEqual(FakeKeychain.made[-1], "end")
        FakeKeychain.made = []
        self.assertEqual(self.module.keychain_end(Path(self.tmp.name) / "missing.app"), 0)
        self.assertEqual(FakeKeychain.made, [])

    def test_the_pair_rigs_keychain_takes_a_bundle_and_label(self):
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        sys.modules.pop("cmux_next_pair_e2e", None)
        import cmux_next_pair_e2e as e2e  # the real one
        keychain = e2e.RigKeychain(str(self.app), bundle="com.example.side", label="cloudmvp")
        self.assertEqual(keychain.bundle, "com.example.side")
        self.assertEqual(keychain.dir, os.path.join(os.path.realpath(self.app.parent), "pair-rig-keychain-cloudmvp"))


if __name__ == "__main__":
    unittest.main()
