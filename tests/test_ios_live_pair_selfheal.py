"""An ios-live pair comes back by itself after its Mac app or its rig keychain record is left behind.

Two pairs stayed down for hours on 2026-12-06 with nobody holding them:

- cmux28 pair 1: every hold refused "state.json exists: the rig's keychain of this tag is already set up". The rig
  keychain's folder sits beside the tagged app in mac-dd; a rebuild removed it while the pair home's search list
  still named it, so the next hold recorded the rig's own keychain as the account's list and default, and end()
  could never put that back. A pair rebuild then replaced the app under the running hold, forget_tag read the
  missing Info.plist again and raised before the keychain was put back.
- cmux12s-mac-mini pair 1: "pair 1: not built; waiting" every 5 min for 10 h. A pair-up's retry cleared mac-dd under
  the running hold and the pair-up never finished, so no failed_base was set, and the hold built again only after
  a failed_base.

This runs cmux_next_pair_e2e.RigKeychain against a fake `security` (the user domain's list and default, and keychain
files on disk), forget_tag with a bundle that is gone, and host.sh's own hold_heal with fakes for the lease, git
and the pair-start it runs.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
HOST_SH = ROOT / "scripts" / "ios-live" / "host.sh"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import cmux_next_pair_e2e as e2e  # noqa: E402

NO_DEFAULT = "security: SecKeychainCopyDomainDefault user: A default keychain could not be found.\n"


class FakeSecurity:
    """`security` for one HOME: the user domain's search list and default, keychain files on disk. delete-keychain
    takes a keychain out of the list and unsets it as the default, as macOS does in the user's GUI session; a default
    whose file is gone reads as no default."""

    def __init__(self, search=(), default=None):
        self.search, self.default, self.calls = list(search), default, []

    def __call__(self, *argv):
        self.calls.append(argv[0])
        cmd, args = argv[0], list(argv[1:])
        if cmd == "list-keychains":
            if "-s" in args:
                self.search = [os.path.realpath(p) for p in args[args.index("-s") + 1:]] or self.search
                return 0, "", ""
            return 0, "".join(f'    "{p}"\n' for p in self.search), ""
        if cmd == "default-keychain":
            if "-s" in args:
                self.default = os.path.realpath(args[-1])
                return 0, "", ""
            if self.default and os.path.exists(self.default):
                return 0, f'    "{self.default}"\n', ""
            return 1, "", NO_DEFAULT
        path = os.path.realpath(args[-1]) if args else ""
        if cmd == "create-keychain":
            if os.path.exists(path):
                return 48, "", "A keychain with the same name already exists."
            Path(path).write_text("keychain")
            if path not in self.search:
                self.search.append(path)
            return 0, "", ""
        if cmd == "delete-keychain":
            if not os.path.exists(path):
                return 50, "", "The specified keychain could not be found."
            os.unlink(path)
            self.search = [k for k in self.search if k != path]
            if self.default == path:
                self.default = None
            return 0, "", ""
        if cmd in ("set-keychain-settings", "unlock-keychain"):
            return (0, "", "") if os.path.exists(path) else (50, "", "The specified keychain could not be found.")
        raise AssertionError(f"unexpected security {argv}")


class RigKeychainTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(os.path.realpath(tempfile.mkdtemp()))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "pairs" / "1" / "home"
        self.home.mkdir(parents=True)
        self.products = self.tmp / "pairs" / "1" / "mac-dd" / "Build" / "Products" / "Debug"
        self.app = self.products / "cmux DEV livepair-test-1.app"
        (self.app / "Contents").mkdir(parents=True)
        patch = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        patch.start()
        self.addCleanup(patch.stop)
        forget = mock.patch.object(e2e, "forget_keychain", lambda bundle, keychain: None)
        forget.start()
        self.addCleanup(forget.stop)
        self.login = str(self.home / "Library" / "Keychains" / "login.keychain-db")

    def keychain(self, security):
        patch = mock.patch.object(e2e.RigKeychain, "_security", staticmethod(security))
        patch.start()
        self.addCleanup(patch.stop)
        return e2e.RigKeychain(str(self.app), bundle="com.cmuxterm.app.debug.livepair.test.1", label="livepair-test-1")

    def record(self, kc, **saved):
        os.makedirs(kc.dir, mode=0o700, exist_ok=True)
        Path(kc.state).write_text(json.dumps(saved))

    def test_a_run_puts_the_accounts_list_and_default_back(self):
        Path(self.login).parent.mkdir(parents=True)
        Path(self.login).write_text("login")
        security = FakeSecurity([self.login], self.login)
        kc = self.keychain(security)
        self.assertIn("first of 2 in the search list", kc.start())
        self.assertEqual((security.search, security.default), ([kc.path, self.login], kc.path))
        self.assertEqual(json.loads(Path(kc.state).read_text())["pid"], os.getpid())
        self.assertTrue(kc.end())
        self.assertEqual((security.search, security.default), ([self.login], self.login))
        self.assertFalse(os.path.exists(kc.dir))

    def test_a_record_that_holds_the_rigs_own_keychain_is_put_back(self):
        # cmux28 pair 1 from 2026-12-06 18:14Z: the list names the rig keychain, its file is gone, the record says
        # the account's list and default were the rig's own.
        security = FakeSecurity()
        kc = self.keychain(security)
        security.search, security.default = [kc.path], kc.path
        self.record(kc, search=[kc.path], default=kc.path)
        self.assertTrue(kc.end())
        self.assertEqual((security.search, security.default), ([], None))
        self.assertFalse(os.path.exists(kc.dir))
        self.assertIn("create-keychain", security.calls, "only delete-keychain takes a gone keychain out of the list")
        self.assertIn("first of 1 in the search list", kc.start())
        self.assertTrue(kc.end())
        self.assertEqual((security.search, security.default), ([], None))

    def test_a_list_that_still_names_a_gone_rig_keychain_is_not_recorded_as_the_accounts(self):
        # cmux28 pair 1, 2026-12-06 13:26Z: mac-dd was rebuilt, the pair home's list still named the old rig keychain.
        security = FakeSecurity()
        kc = self.keychain(security)
        security.search, security.default = [kc.path], kc.path
        kc.start()
        saved = json.loads(Path(kc.state).read_text())
        self.assertEqual((saved["search"], saved["default"]), ([], None))
        self.assertTrue(kc.end())
        self.assertEqual((security.search, security.default), ([], None))

    def test_a_record_of_a_run_that_is_gone_is_ended_before_the_next_start(self):
        security = FakeSecurity()
        kc = self.keychain(security)
        gone = subprocess.Popen([sys.executable, "-c", "pass"])
        gone.wait()
        kc.start()  # a run set it up ...
        record = json.loads(Path(kc.state).read_text())
        record["pid"] = gone.pid  # ... and was killed before its teardown
        Path(kc.state).write_text(json.dumps(record))
        again = e2e.RigKeychain(str(self.app), bundle=kc.bundle, label="livepair-test-1")
        self.assertIn("first of 1 in the search list", again.start())
        self.assertEqual(json.loads(Path(kc.state).read_text())["pid"], os.getpid())
        self.assertTrue(again.end())
        self.assertEqual((security.search, security.default), ([], None))

    def test_a_record_with_no_pid_is_a_run_that_is_gone(self):
        security = FakeSecurity()
        kc = self.keychain(security)
        self.record(kc, search=[], default=None)
        kc.start()
        self.assertTrue(kc.end())

    def test_a_live_runs_keychain_is_left_alone(self):
        security = FakeSecurity()
        kc = self.keychain(security)
        live = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        self.addCleanup(live.wait)
        self.addCleanup(live.kill)
        self.record(kc, search=[], default=None, pid=live.pid)
        with self.assertRaisesRegex(SystemExit, f"held by pid {live.pid}"):
            kc.start()
        self.assertFalse(kc.end(), "the refused run's teardown must not end the live run's keychain")
        self.assertTrue(os.path.exists(kc.state))

    def test_forget_tag_puts_the_keychain_back_when_the_bundle_is_gone(self):
        # cmux28 pair 1, 2026-12-06 18:13Z: a rebuild replaced the app under the hold; step_tag found no Info.plist.
        security = FakeSecurity()
        kc = self.keychain(security)
        kc.start()
        shutil.rmtree(self.app)
        files = []
        with mock.patch.object(e2e, "_forget_tag_files", lambda *a: files.append(a)):
            e2e.forget_tag(str(self.app), kc, (kc.bundle, "livepair-test-1", {}))
        self.assertEqual((security.search, security.default), ([], None))
        self.assertFalse(os.path.exists(kc.dir))
        self.assertEqual(files, [(str(self.app), kc.bundle, "livepair-test-1", {})])

    def test_tag_app_is_unregistered_by_exact_path_and_failure_is_nonfatal(self):
        source = subprocess.check_output(
            ["git", "show", "HEAD:scripts/ci/cmux_next_pair_e2e.py"], cwd=ROOT, text=True
        )
        match = re.search(r"^def _forget_tag_launchservices\(app\):\n.*?(?=^def )", source, re.M | re.S)
        self.assertIsNotNone(match)
        namespace = {"LSREGISTER": e2e.LSREGISTER, "os": e2e.os, "subprocess": e2e.subprocess}
        exec(compile(match.group(0), "cmux_next_pair_e2e.py", "exec"), namespace)
        with mock.patch.object(e2e.os.path, "exists", return_value=True), \
                mock.patch.object(e2e.subprocess, "run", side_effect=OSError("lsregister unavailable")) as run:
            namespace["_forget_tag_launchservices"](str(self.app))
        run.assert_called_once_with([e2e.LSREGISTER, "-u", str(self.app)],
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    stdin=subprocess.DEVNULL, timeout=60)

    def test_the_rig_passes_its_own_keychain_and_tag_to_forget_tag(self):
        text = (ROOT / "scripts" / "ci" / "cmux_next_pair_e2e.py").read_text()
        self.assertIn("keychain = RigKeychain(a.mac_app, mac_bundle, tag)", text)
        self.assertIn("forget_tag(a.mac_app, keychain, (mac_bundle, tag, ls_env))", text)


def fn(text: str, name: str) -> str:
    """host.sh's function NAME, up to its closing brace: a line of its own, or `; }` closing its last line."""
    match = re.search(rf"^{name}\(\) \{{.*?(?:^\}}|; \}})$\n", text, re.S | re.M)
    assert match, f"host.sh has no {name}"
    return match.group(0)


# The detached rebuild hold_heal starts (`bash "$self" pair-start`): logged, nothing else.
FAKE_SELF = 'echo "$*" >>"$FAKE_CALLS"\n'


class HoldHealTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        (self.tmp / "lease").mkdir()
        self.calls = self.tmp / "calls.log"
        self.calls.touch()
        (self.tmp / "self.sh").write_text(FAKE_SELF)
        text = HOST_SH.read_text()
        self.functions = "".join(fn(text, name) for name in ("state_get", "state_set", "lock_busy", "hold_heal"))
        self.write_state(base="a" * 40, failed_base="", mac_app=str(self.tmp / "gone.app"))

    def write_state(self, **state):
        (self.tmp / "state.json").write_text(json.dumps(state))

    def state(self):
        return json.loads((self.tmp / "state.json").read_text())

    def heal(self, tip="b" * 40, holder=""):
        script = ("set -euo pipefail\n"
                  'root="$ROOT_DIR"; pair=1; src="$ROOT_DIR/src"; branch=feat-cmux-next; self="$ROOT_DIR/self.sh"\n'
                  'drive_lock="$root/lease/drive.lock"\n'
                  'lease() { printf \'{"owner": "%s"}\\n\' "$FAKE_HOLDER"; }\n'
                  'git() { case "$*" in *fetch*) echo "fetch" >>"$FAKE_CALLS" ;; *rev-parse*) echo "$FAKE_TIP" ;; esac; }\n'
                  + self.functions + "hold_heal\n")
        env = dict(os.environ, ROOT_DIR=str(self.tmp), FAKE_CALLS=str(self.calls), FAKE_TIP=tip, FAKE_HOLDER=holder)
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def starts(self):
        return self.calls.read_text().count("pair-start")

    def test_a_vanished_mac_app_with_no_failed_base_is_built_at_the_tip(self):
        out = self.heal()
        self.assertIn("pair 1: not built; building at the tip bbbbbbbbbbbb", out)
        self.assertEqual(self.starts(), 1)
        self.assertEqual(self.state()["heal_base"], "b" * 40)

    def test_once_per_tip(self):
        self.heal()
        self.heal()
        self.assertEqual(self.starts(), 1, "a tip the heal already tried is not built again")
        self.heal(tip="c" * 40)
        self.assertEqual(self.starts(), 2, "a new tip is")

    def test_not_at_the_base_whose_mac_build_failed(self):
        self.write_state(failed_base="b" * 40)
        self.heal()
        self.assertEqual(self.starts(), 0)
        out = self.heal(tip="c" * 40)
        self.assertIn("not built (failed at bbbbbbbbbbbb); building at the tip cccccccccccc", out)
        self.assertEqual(self.starts(), 1)

    def test_a_held_pair_is_left_to_its_holder(self):
        self.heal(holder="ovn-C/75488")
        self.assertEqual(self.starts(), 0)
        self.assertNotIn("heal_base", self.state())

    def test_not_while_a_pair_up_holds_the_drive_lock(self):
        lock = subprocess.Popen([sys.executable, "-c", "import fcntl, sys, time\n"
                                 "f = open(sys.argv[1], 'a'); fcntl.flock(f, fcntl.LOCK_EX)\n"
                                 "print('locked', flush=True); time.sleep(30)", str(self.tmp / "lease" / "drive.lock")],
                                stdout=subprocess.PIPE, text=True)
        self.addCleanup(lock.stdout.close)
        self.addCleanup(lock.wait)
        self.addCleanup(lock.kill)
        self.assertEqual(lock.stdout.readline().strip(), "locked")
        self.heal()
        self.assertEqual(self.starts(), 0)

    def test_no_tip_no_build(self):
        self.heal(tip="")
        self.assertEqual(self.starts(), 0)

    def test_the_hold_heals_a_missing_bundle_and_a_good_pair_up_clears_the_heal(self):
        text = HOST_SH.read_text()
        hold = text[text.index("  _pair-hold)"):]
        hold = hold[:hold.index(";;")]
        self.assertIn('if [[ ! -f "$mac_app/Contents/Info.plist" || ! -d "$app" ]]; then', hold)
        self.assertIn("hold_heal", hold)
        self.assertRegex(text, r'state_set mac_app="[^"]+" tag="\$tag" failed_base= heal_base= ')


if __name__ == "__main__":
    unittest.main()
