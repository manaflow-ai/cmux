#!/usr/bin/env python3
"""bench_launch's socket paths follow the app (ControlSocketPath.swift), and a proof refuses before asserting.

2026-12-11: a proof script (home-open-placement.py, ask-418) ran its app and printed product FAIL lines while
the app had made no socket at the path the script built from NX_APP_TAG. The scripts looked for the socket only in
classic's `~/.local/state/cmux` (NEXT moved it to `~/.local/state/cmux-next` in #53567) and only under the tag's
name, while a bundle whose id does not end in its tag listens on `cmux-debug--<key hash>.sock`.
"""
import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HERE))
import bench_launch as bl  # noqa: E402


def make_app(root, name, bundle_id, tag=None):
    app = os.path.join(root, name)
    os.makedirs(os.path.join(app, "Contents"))
    info = {"CFBundleIdentifier": bundle_id}
    if tag:
        info["LSEnvironment"] = {"CMUX_TAG": tag}
    with open(os.path.join(app, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump(info, f)
    return app


class SocketPaths(unittest.TestCase):
    def setUp(self):
        self.home = "/Users/cmux"
        patcher = mock.patch.object(bl, "account_home", lambda: self.home)
        patcher.start()
        self.addCleanup(patcher.stop)
        env = mock.patch.dict(os.environ, {"HOME": self.home})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop("NX_APP", None)

    def test_next_s_own_state_folder_comes_first(self):
        self.assertEqual(bl.socket_candidates("split-spring"), [
            "/Users/cmux/.local/state/cmux-next/cmux-debug-split-spring.sock",
            "/Users/cmux/.local/state/cmux/cmux-debug-split-spring.sock",
            "/tmp/cmux-debug-split-spring.sock",
        ])

    def test_an_app_whose_id_does_not_end_in_its_tag_is_found_by_its_key_name(self):
        with tempfile.TemporaryDirectory() as root:
            app = make_app(root, "cmux DEV rjar.app", "com.cmuxterm.app.debug.rjar.capslot2", tag="rjar")
            got = bl.socket_candidates("rjar", app=app)
        self.assertEqual(got[0], "/Users/cmux/.local/state/cmux-next/cmux-debug--7c2fab35.sock")
        self.assertIn("/tmp/cmux-debug--7c2fab35.sock", got)
        self.assertIn("/tmp/cmux-debug-rjar.sock", got)  # the tag's name stays a fallback

    def test_nx_app_is_the_default_app(self):
        with tempfile.TemporaryDirectory() as root:
            app = make_app(root, "cmux DEV rjar.app", "com.cmuxterm.app.debug.rjar.capslot2", tag="rjar")
            with mock.patch.dict(os.environ, {"NX_APP": app}):
                self.assertEqual(bl.socket_candidates("rjar")[0],
                                 "/Users/cmux/.local/state/cmux-next/cmux-debug--7c2fab35.sock")

    def test_no_socket_refuses_before_any_assertion(self):
        ticks = iter(range(0, 1000))
        with tempfile.TemporaryDirectory() as root:
            log = os.path.join(root, "app.log")
            with open(log, "w") as f:
                f.write("cmux: ignored inherited CMUX_DEV_BACKEND_MODE\n")
            with mock.patch("builtins.print") as printed, self.assertRaises(SystemExit) as stop:
                bl.require_socket([os.path.join(root, "none.sock")], timeout=3, log_path=log,
                                  clock=lambda: next(ticks), sleep=lambda _s: None)
        self.assertEqual(stop.exception.code, 2)
        line = printed.call_args[0][0]
        self.assertTrue(line.startswith("no automation socket"), line)
        self.assertIn("ignored inherited CMUX_DEV_BACKEND_MODE", line)
        self.assertNotIn("FAIL", line)

    def test_an_existing_socket_is_returned(self):
        with tempfile.TemporaryDirectory() as root:
            sock = os.path.join(root, "s.sock")
            open(sock, "w").close()
            self.assertEqual(bl.require_socket([os.path.join(root, "x.sock"), sock], timeout=0), sock)


if __name__ == "__main__":
    unittest.main()
