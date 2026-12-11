#!/usr/bin/env python3
"""cpu-duress's cmux arm starts the bundle's own acpmux when the app has not bound its socket in time."""
import importlib.util
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("cpu_duress", os.path.join(HERE, "..", "cpu-duress.py"))
cd = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cd)


class FakeApp:
    def __init__(self, code=None):
        self.code = code

    def poll(self):
        return self.code


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += 1.0


class Done:
    returncode = 0
    stdout = "running"
    stderr = ""


class OwnDaemonTests(unittest.TestCase):
    def test_argv_is_the_bundles_acpmux_daemon_start(self):
        self.assertEqual(cd.daemon_start_argv("/A/cmux NIGHTLY.app"),
                         ["/A/cmux NIGHTLY.app/Contents/Resources/bin/acpmux", "daemon", "start"])

    def test_app_bound_socket_needs_no_own_start(self):
        clock, runs = Clock(), []
        bound = {"at": 3.0}
        got = cd.start_own_daemon_if_absent("/A.app", {}, "/tmp/s", FakeApp(), "/h",
                                            exists=lambda _p: clock.now >= bound["at"],
                                            run=lambda *a, **k: runs.append(a), clock=clock, sleep=clock.sleep)
        self.assertEqual(got["by"], "app")
        self.assertEqual(runs, [])

    def test_no_socket_from_app_starts_own_daemon_once_with_same_env(self):
        clock, runs = Clock(), []
        env = {"ACPMUX_HOME": "/h/acpmux-home", "ACPMUX_SOCKET": "/tmp/s"}

        def run(argv, **kw):
            runs.append((argv, kw["env"]))
            return Done()
        got = cd.start_own_daemon_if_absent("/A.app", env, "/tmp/s", FakeApp(), "/h",
                                            exists=lambda _p: bool(runs) and clock.now > cd.APP_DAEMON_WAIT_S + 3,
                                            run=run, clock=clock, sleep=clock.sleep)
        self.assertEqual(got["by"], "cli")
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0][0][-2:], ["daemon", "start"])
        self.assertIs(runs[0][1], env)

    def test_gives_up_after_the_bound_and_says_so(self):
        clock = Clock()
        with self.assertRaises(RuntimeError) as caught:
            cd.start_own_daemon_if_absent("/A.app", {}, "/tmp/s", FakeApp(), "/nonexistent-home",
                                          exists=lambda _p: False, run=lambda *a, **k: Done(),
                                          clock=clock, sleep=clock.sleep)
        self.assertIn("own start", str(caught.exception))


if __name__ == "__main__":
    sys.exit(unittest.main())
