"""ios-live's supervisor reads a slot's app as running from the host's process list (host.sh app_running).

The old probe (`simctl spawn launchctl list` under a 20 s bound) took 22 s on a busy slot host, so a live app read
as dead and the supervisor reinstalled it every pass (cmux29 pair 1, 2026-12-06: relaunched every ~3 min, ~130 s
each, 40 times, while the listing that did finish showed the app up). This runs host.sh's own app_running and
supervise_one against a stand-in app process at the path a simulator app has, with a fake `xcrun` for the
device's launchctl listing:
  - the app is found in the host's process list at once, without asking the device;
  - another device's app, or another app on this device, is not this one;
  - the listing is asked only when the process list shows no app, and a listing that times out or fails is
    "cannot tell": supervise_one logs it and does not relaunch;
  - a listing that finishes without the app still relaunches it.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HOST_SH = Path(__file__).resolve().parents[1] / "scripts" / "ios-live" / "host.sh"
BUNDLE_ID = "dev.cmux.mobile.livepair-test-1"

# The device's `simctl spawn UDID launchctl list`: FAKE_LIST says how it answers, every call is logged.
FAKE_XCRUN = r'''#!/usr/bin/env bash
echo "$*" >>"$FAKE_CALLS"
case "${FAKE_LIST:-none}" in
  app) printf 'PID\tStatus\tLabel\n4242\t0\tUIKitApplication:%s[09af][rb-legacy]\n' "$FAKE_BUNDLE" ;;
  none) printf 'PID\tStatus\tLabel\n-\t0\tcom.apple.springboard\n' ;;
  slow) exec sleep 30 ;;
  fail) echo "An error was encountered processing the command" >&2; exit 149 ;;
esac
'''

# The relaunch supervise_one starts (`bounded 120 bash "$self" _launch`): logged, nothing else.
FAKE_SELF = r'''#!/usr/bin/env bash
echo "$*" >>"$FAKE_CALLS"
'''


def fn(text: str, name: str) -> str:
    one_line = re.search(rf"^{name}\(\) \{{.*\}}$\n", text, re.M)
    if one_line:
        return one_line.group(0)
    match = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", text, re.S | re.M)
    assert match, f"host.sh has no {name}"
    return match.group(0)


class AppRunningTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # The fakes once for the class: macOS checks every new executable at its first run (about a second each).
        cls.fakes = Path(tempfile.mkdtemp())
        for name, body in (("xcrun", FAKE_XCRUN), ("self.sh", FAKE_SELF)):
            (cls.fakes / name).write_text(body)
            (cls.fakes / name).chmod(0o755)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.fakes, True)

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.sims = self.tmp / "pairs" / "1" / "sims"
        self.udid = "02AC0F61-B666-4029-BB22-1B7A26570598"
        self.bin = self.fakes
        self.calls_log = self.tmp / "calls.log"
        self.calls_log.touch()
        text = HOST_SH.read_text()
        # host.sh's own bounded, with the bound a test asks for (BOUND), so a timeout takes 1 s here, not 20.
        self.functions = (fn(text, "bounded").replace("bounded() {", "real_bounded() {", 1)
                          + 'bounded() { real_bounded "${BOUND:-$1}" "${@:2}"; }\n'
                          + fn(text, "app_running") + fn(text, "supervise_one"))

    def run_bash(self, body: str, listing: str = "none", **extra: str) -> subprocess.CompletedProcess:
        script = ("set -euo pipefail\n"
                  'sims="$SIMS"; udid="$UDID"; bundle_id="$FAKE_BUNDLE"; root="$ROOT_DIR"; pair=""\n'
                  'device_name=cmux-ios-live-pair-1; self="$FAKE_SELF"\n'
                  + self.functions + body)
        env = dict(os.environ, SIMS=str(self.sims), UDID=self.udid, FAKE_BUNDLE=BUNDLE_ID, FAKE_LIST=listing,
                   FAKE_CALLS=str(self.calls_log), FAKE_SELF=str(self.bin / "self.sh"), ROOT_DIR=str(self.tmp),
                   PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}", **extra)
        return subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)

    def probe(self, listing: str = "none", app_name: str = "CmuxMobileApp.app", **extra: str) -> int:
        body = 'app_name="$APP_NAME"; rc=0; app_running || rc=$?; echo "unknown=$app_unknown"; exit $rc\n'
        result = self.run_bash(body, listing, APP_NAME=app_name, **extra)
        self.last_out = result.stdout + result.stderr
        return result.returncode

    def supervise(self, listing: str, **extra: str) -> str:
        stubs = ('state_get() { case "$1" in bundle_id) echo "$FAKE_BUNDLE";; '
                 'app) echo "/x/dd/Build/Products/Demo-iphonesimulator/CmuxMobileApp.app";; esac; }\n'
                 'find_udid() { echo "$UDID Booted"; }\n'
                 'now_ms() { echo 0; }\n'
                 'recover_device() { echo recover >>"$FAKE_CALLS"; }\n'
                 'live_patch_top() { :; }\n'
                 'restart_record() { echo "restart $*" >>"$FAKE_CALLS"; }\n'
                 'mkdir -p "$root/logs"\n')
        result = self.run_bash(stubs + "supervise_one\n", listing, **extra)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def calls(self) -> str:
        return self.calls_log.read_text()

    def start_app(self, udid, name="CmuxMobileApp"):
        app = self.sims / udid / f"data/Containers/Bundle/Application/7C3E0D7D-AE58/{name}.app"
        app.mkdir(parents=True)
        exe = app / name
        # A link to the real `sleep`, not a copy: macOS kills a copied platform binary at exec, and argv[0] (what the
        # process list shows) is still the path the app runs from.
        exe.symlink_to(os.path.realpath(shutil.which("sleep")))
        proc = subprocess.Popen([str(exe), "30"])
        self.addCleanup(proc.wait)
        self.addCleanup(proc.kill)
        time.sleep(0.2)
        return proc

    # --- app_running ----------------------------------------------------------------------------------------------

    def test_a_running_app_reads_as_running_at_once(self):
        self.start_app(self.udid)
        started = time.monotonic()
        self.assertEqual(self.probe(listing="slow"), 0, self.last_out)
        self.assertLess(time.monotonic() - started, 5)
        self.assertNotIn("launchctl list", self.calls(), "a running app never waits on the device's listing")

    def test_any_app_counts_when_the_state_names_none(self):
        self.start_app(self.udid)
        self.assertEqual(self.probe(listing="slow", app_name=""), 0, self.last_out)

    def test_no_app_reads_as_not_running(self):
        self.assertEqual(self.probe(), 1, self.last_out)
        self.assertIn(f"spawn {self.udid} launchctl list", self.calls())

    def test_another_devices_app_is_not_this_ones(self):
        self.start_app("11111111-2222-3333-4444-555555555555")
        self.assertEqual(self.probe(), 1, self.last_out)

    def test_another_app_on_this_device_is_not_this_one(self):
        self.start_app(self.udid, name="CmuxMobileAppUITests-Runner")
        self.assertEqual(self.probe(), 1, self.last_out)

    def test_a_command_that_only_names_the_path_is_not_the_app(self):
        app = self.sims / self.udid / "data/Containers/Bundle/Application/7C3E0D7D-AE58/CmuxMobileApp.app"
        app.mkdir(parents=True)
        proc = subprocess.Popen([shutil.which("sleep"), "30", str(app / "CmuxMobileApp")],
                                stderr=subprocess.DEVNULL)
        self.addCleanup(proc.wait)
        self.addCleanup(proc.kill)
        time.sleep(0.2)
        self.assertEqual(self.probe(), 1, self.last_out)

    def test_an_exited_app_reads_as_not_running(self):
        proc = self.start_app(self.udid)
        proc.kill()
        proc.wait()
        self.assertEqual(self.probe(), 1, self.last_out)

    def test_the_listing_still_finds_an_app_the_process_list_does_not_show(self):
        self.assertEqual(self.probe(listing="app"), 0, self.last_out)

    def test_a_listing_that_times_out_cannot_tell(self):
        started = time.monotonic()
        self.assertEqual(self.probe(listing="slow", BOUND="1"), 2, self.last_out)
        self.assertLess(time.monotonic() - started, 10)
        self.assertIn("timed out", self.last_out)

    def test_a_listing_that_fails_cannot_tell(self):
        self.assertEqual(self.probe(listing="fail"), 2, self.last_out)
        self.assertIn("failed (exit 149)", self.last_out)

    # --- supervise_one --------------------------------------------------------------------------------------------

    def test_supervise_leaves_a_running_app_alone(self):
        self.start_app(self.udid)
        out = self.supervise("slow")
        self.assertEqual(out, "")
        self.assertNotIn("_launch", self.calls())
        self.assertNotIn("launchctl list", self.calls())

    def test_a_slow_listing_does_not_relaunch(self):
        out = self.supervise("slow", BOUND="1")
        self.assertIn("cannot tell whether the app runs", out)
        self.assertIn("no relaunch this pass", out)
        self.assertNotIn("_launch", self.calls())
        self.assertNotIn("restart ", self.calls())

    def test_a_failed_listing_does_not_relaunch(self):
        out = self.supervise("fail")
        self.assertIn("cannot tell whether the app runs", out)
        self.assertNotIn("_launch", self.calls())

    def test_another_devices_app_does_not_keep_this_one_from_its_relaunch(self):
        self.start_app("11111111-2222-3333-4444-555555555555")
        out = self.supervise("none")
        self.assertIn("app not running -> relaunch", out)
        self.assertIn("_launch", self.calls())

    def test_an_app_the_listing_shows_gone_is_relaunched(self):
        out = self.supervise("none")
        self.assertIn("app not running -> relaunch", out)
        self.assertIn("_launch", self.calls())


if __name__ == "__main__":
    unittest.main()
