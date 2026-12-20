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

import concurrent.futures
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
import uuid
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


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class AppRunningTest(unittest.TestCase):
    UDID = "02AC0F61-B666-4029-BB22-1B7A26570598"

    @classmethod
    def setUpClass(cls):
        # The fakes once for the class: macOS checks every new executable at its first run (about a second each),
        # and pre-creating them on the main thread avoids ETXTBSY under ThreadPoolExecutor.
        cls.fakes = Path(tempfile.mkdtemp(prefix="app-running-fakes-"))
        for name, body in (("xcrun", FAKE_XCRUN), ("self.sh", FAKE_SELF)):
            (cls.fakes / name).write_text(body)
            (cls.fakes / name).chmod(0o755)
        text = HOST_SH.read_text()
        # host.sh's own bounded, with the bound a test asks for (BOUND), so a timeout takes 1 s here, not 20.
        cls._functions = (fn(text, "bounded").replace("bounded() {", "real_bounded() {", 1)
                          + 'bounded() { real_bounded "${BOUND:-$1}" "${@:2}"; }\n'
                          + fn(text, "app_running") + fn(text, "supervise_one"))
        cls._sleep_bin = os.path.realpath(shutil.which("sleep"))

        scenarios = (
            "running_at_once",
            "any_app_counts",
            "no_app",
            "another_device",
            "another_app",
            "path_in_args_only",
            "exited_app",
            "listing_finds_app",
            "listing_times_out",
            "listing_fails",
            "supervise_running",
            "supervise_slow",
            "supervise_failed",
            "supervise_another_device",
            "supervise_gone",
        )
        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.fakes, True)

    @classmethod
    def _run_bash(cls, tmp: Path, sims: Path, calls_log: Path, udid: str, body: str, listing: str = "none",
                  **extra: str) -> subprocess.CompletedProcess:
        script = ("set -euo pipefail\n"
                  'sims="$SIMS"; udid="$UDID"; bundle_id="$FAKE_BUNDLE"; root="$ROOT_DIR"; pair=""\n'
                  'device_name=cmux-ios-live-pair-1; self="$FAKE_SELF"\n'
                  + cls._functions + body)
        env = dict(os.environ, SIMS=str(sims), UDID=udid, FAKE_BUNDLE=BUNDLE_ID, FAKE_LIST=listing,
                   FAKE_CALLS=str(calls_log), FAKE_SELF=str(cls.fakes / "self.sh"), ROOT_DIR=str(tmp),
                   PATH=f"{cls.fakes}{os.pathsep}{os.environ['PATH']}", **extra)
        return subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60)

    @classmethod
    def _probe(cls, tmp: Path, sims: Path, calls_log: Path, udid: str, listing: str = "none",
               app_name: str = "CmuxMobileApp.app", **extra: str) -> tuple[int, str]:
        body = 'app_name="$APP_NAME"; rc=0; app_running || rc=$?; echo "unknown=$app_unknown"; exit $rc\n'
        result = cls._run_bash(tmp, sims, calls_log, udid, body, listing, APP_NAME=app_name, **extra)
        return result.returncode, result.stdout + result.stderr

    @classmethod
    def _supervise(cls, tmp: Path, sims: Path, calls_log: Path, udid: str, listing: str,
                   **extra: str) -> subprocess.CompletedProcess:
        stubs = ('state_get() { case "$1" in bundle_id) echo "$FAKE_BUNDLE";; '
                 'app) echo "/x/dd/Build/Products/Demo-iphonesimulator/CmuxMobileApp.app";; esac; }\n'
                 'find_udid() { echo "$UDID Booted"; }\n'
                 'now_ms() { echo 0; }\n'
                 'recover_device() { echo recover >>"$FAKE_CALLS"; }\n'
                 'live_patch_top() { :; }\n'
                 'restart_record() { echo "restart $*" >>"$FAKE_CALLS"; }\n'
                 'mkdir -p "$root/logs"\n')
        return cls._run_bash(tmp, sims, calls_log, udid, stubs + "supervise_one\n", listing, **extra)

    @classmethod
    def _start_app(cls, sims: Path, udid: str, name: str = "CmuxMobileApp") -> subprocess.Popen:
        app = sims / udid / f"data/Containers/Bundle/Application/7C3E0D7D-AE58/{name}.app"
        app.mkdir(parents=True)
        exe = app / name
        # A link to the real `sleep`, not a copy: macOS kills a copied platform binary at exec, and argv[0] (what the
        # process list shows) is still the path the app runs from.
        exe.symlink_to(cls._sleep_bin)
        proc = subprocess.Popen([str(exe), "30"])
        time.sleep(0.2)
        return proc

    @classmethod
    def _run_scenario(cls, name: str):
        tmp = Path(tempfile.mkdtemp(prefix=f"app-running-{name}-"))
        sims = tmp / "pairs" / "1" / "sims"
        calls_log = tmp / "calls.log"
        udid = str(uuid.uuid4()).upper()
        calls_log.touch()
        procs: list[subprocess.Popen] = []
        try:
            if name == "running_at_once":
                procs.append(cls._start_app(sims, udid))
                started = time.monotonic()
                rc, out = cls._probe(tmp, sims, calls_log, udid, listing="slow")
                return name, {"rc": rc, "out": out, "elapsed": time.monotonic() - started, "calls": calls_log.read_text()}
            if name == "any_app_counts":
                procs.append(cls._start_app(sims, udid))
                rc, out = cls._probe(tmp, sims, calls_log, udid, listing="slow", app_name="")
                return name, {"rc": rc, "out": out}
            if name == "no_app":
                rc, out = cls._probe(tmp, sims, calls_log, udid)
                return name, {"rc": rc, "out": out, "calls": calls_log.read_text(), "udid": udid}
            if name == "another_device":
                procs.append(cls._start_app(sims, "11111111-2222-3333-4444-555555555555"))
                rc, out = cls._probe(tmp, sims, calls_log, udid)
                return name, {"rc": rc, "out": out}
            if name == "another_app":
                procs.append(cls._start_app(sims, udid, name="CmuxMobileAppUITests-Runner"))
                rc, out = cls._probe(tmp, sims, calls_log, udid)
                return name, {"rc": rc, "out": out}
            if name == "path_in_args_only":
                app = sims / udid / "data/Containers/Bundle/Application/7C3E0D7D-AE58/CmuxMobileApp.app"
                app.mkdir(parents=True)
                proc = subprocess.Popen([shutil.which("sleep"), "30", str(app / "CmuxMobileApp")],
                                        stderr=subprocess.DEVNULL)
                procs.append(proc)
                time.sleep(0.2)
                rc, out = cls._probe(tmp, sims, calls_log, udid)
                return name, {"rc": rc, "out": out}
            if name == "exited_app":
                proc = cls._start_app(sims, udid)
                proc.kill()
                proc.wait()
                rc, out = cls._probe(tmp, sims, calls_log, udid)
                return name, {"rc": rc, "out": out}
            if name == "listing_finds_app":
                rc, out = cls._probe(tmp, sims, calls_log, udid, listing="app")
                return name, {"rc": rc, "out": out}
            if name == "listing_times_out":
                started = time.monotonic()
                rc, out = cls._probe(tmp, sims, calls_log, udid, listing="slow", BOUND="1")
                return name, {"rc": rc, "out": out, "elapsed": time.monotonic() - started}
            if name == "listing_fails":
                rc, out = cls._probe(tmp, sims, calls_log, udid, listing="fail")
                return name, {"rc": rc, "out": out}
            if name == "supervise_running":
                procs.append(cls._start_app(sims, udid))
                res = cls._supervise(tmp, sims, calls_log, udid, "slow")
                return name, {"res": res, "calls": calls_log.read_text()}
            if name == "supervise_slow":
                res = cls._supervise(tmp, sims, calls_log, udid, "slow", BOUND="1")
                return name, {"res": res, "calls": calls_log.read_text()}
            if name == "supervise_failed":
                res = cls._supervise(tmp, sims, calls_log, udid, "fail")
                return name, {"res": res, "calls": calls_log.read_text()}
            if name == "supervise_another_device":
                procs.append(cls._start_app(sims, "11111111-2222-3333-4444-555555555555"))
                res = cls._supervise(tmp, sims, calls_log, udid, "none")
                return name, {"res": res, "calls": calls_log.read_text()}
            if name == "supervise_gone":
                res = cls._supervise(tmp, sims, calls_log, udid, "none")
                return name, {"res": res, "calls": calls_log.read_text()}
            raise AssertionError(f"unknown scenario: {name}")
        finally:
            for proc in procs:
                if proc.poll() is None:
                    proc.kill()
                proc.wait()
            shutil.rmtree(tmp, True)

    # --- app_running ----------------------------------------------------------------------------------------------

    def test_a_running_app_reads_as_running_at_once(self):
        d = self._results["running_at_once"]
        self.assertEqual(d["rc"], 0, d["out"])
        self.assertLess(d["elapsed"], 5)
        self.assertNotIn("launchctl list", d["calls"], "a running app never waits on the device's listing")

    def test_any_app_counts_when_the_state_names_none(self):
        d = self._results["any_app_counts"]
        self.assertEqual(d["rc"], 0, d["out"])

    def test_no_app_reads_as_not_running(self):
        d = self._results["no_app"]
        self.assertEqual(d["rc"], 1, d["out"])
        self.assertIn(f"spawn {d['udid']} launchctl list", d["calls"])

    def test_another_devices_app_is_not_this_ones(self):
        d = self._results["another_device"]
        self.assertEqual(d["rc"], 1, d["out"])

    def test_another_app_on_this_device_is_not_this_one(self):
        d = self._results["another_app"]
        self.assertEqual(d["rc"], 1, d["out"])

    def test_a_command_that_only_names_the_path_is_not_the_app(self):
        d = self._results["path_in_args_only"]
        self.assertEqual(d["rc"], 1, d["out"])

    def test_an_exited_app_reads_as_not_running(self):
        d = self._results["exited_app"]
        self.assertEqual(d["rc"], 1, d["out"])

    def test_the_listing_still_finds_an_app_the_process_list_does_not_show(self):
        d = self._results["listing_finds_app"]
        self.assertEqual(d["rc"], 0, d["out"])

    def test_a_listing_that_times_out_cannot_tell(self):
        d = self._results["listing_times_out"]
        self.assertEqual(d["rc"], 2, d["out"])
        self.assertLess(d["elapsed"], 10)
        self.assertIn("timed out", d["out"])

    def test_a_listing_that_fails_cannot_tell(self):
        d = self._results["listing_fails"]
        self.assertEqual(d["rc"], 2, d["out"])
        self.assertIn("failed (exit 149)", d["out"])

    # --- supervise_one --------------------------------------------------------------------------------------------

    def test_supervise_leaves_a_running_app_alone(self):
        d = self._results["supervise_running"]
        res = d["res"]
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout, "")
        self.assertNotIn("_launch", d["calls"])
        self.assertNotIn("launchctl list", d["calls"])

    def test_a_slow_listing_does_not_relaunch(self):
        d = self._results["supervise_slow"]
        res = d["res"]
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("cannot tell whether the app runs", res.stdout)
        self.assertIn("no relaunch this pass", res.stdout)
        self.assertNotIn("_launch", d["calls"])
        self.assertNotIn("restart ", d["calls"])

    def test_a_failed_listing_does_not_relaunch(self):
        d = self._results["supervise_failed"]
        res = d["res"]
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("cannot tell whether the app runs", res.stdout)
        self.assertNotIn("_launch", d["calls"])

    def test_another_devices_app_does_not_keep_this_one_from_its_relaunch(self):
        d = self._results["supervise_another_device"]
        res = d["res"]
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("app not running -> relaunch", res.stdout)
        self.assertIn("_launch", d["calls"])

    def test_an_app_the_listing_shows_gone_is_relaunched(self):
        d = self._results["supervise_gone"]
        res = d["res"]
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("app not running -> relaunch", res.stdout)
        self.assertIn("_launch", d["calls"])


if __name__ == "__main__":
    unittest.main()
