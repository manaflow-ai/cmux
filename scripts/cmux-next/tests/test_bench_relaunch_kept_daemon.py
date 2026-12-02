#!/usr/bin/env python3
"""bench_relaunch_reconnect on a tagged DEV build (the perf cron's `relaunch` part, #24569): it finds the app's acpmux
daemon in the ACPMUX_HOME it launched the app with, and it launches with CMUX_DEV_KEEP_HELPERS=1 so the DEV reaper does
not end the daemon a warm or update round relaunches onto. kept_daemon() is the detector for both.

  python3 -I scripts/cmux-next/tests/test_bench_relaunch_kept_daemon.py
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
with mock.patch("ctypes.CDLL"):  # the bench loads macOS libproc when imported; nothing here calls it
    import bench_memory as bm  # noqa: E402
    import bench_relaunch_reconnect as rr  # noqa: E402

APP = "/steps/x/src/artifacts/split-spring/app/cmux DEV split-spring.app"
OTHER = "/step-warm/slot-1/Release/cmux DEV split-spring.app"
ROWS = [(1, 0, "/sbin/launchd"),
        (62362, 1, f"{APP}/Contents/MacOS/cmux DEV"),
        (62491, 1, f"{APP}/Contents/Resources/bin/cmux-tui __dev-reaper --app-pid 62362 --bundle {APP} --bundle-id x"),
        (62500, 1, f"{APP}/Contents/Resources/bin/acpmux daemon run --ready-fd 3"),
        (83986, 1, f"{OTHER}/Contents/Resources/bin/cmux-tui __dev-reaper --app-pid 83975 --bundle {OTHER}")]


class DevReapers(unittest.TestCase):
    def test_only_this_bundles_reaper(self):
        self.assertEqual(bm.dev_reapers(APP, rows=ROWS), [62491])

    def test_none_when_the_app_keeps_its_helpers(self):
        self.assertEqual(bm.dev_reapers(APP, rows=[row for row in ROWS if row[0] != 62491]), [])


class KeptDaemon(unittest.TestCase):
    def test_a_warm_round_onto_the_kept_daemon_is_measured(self):
        self.assertIsNone(rr.kept_daemon("warm", [62500], []))
        self.assertIsNone(rr.kept_daemon("update", [62500], []))
        self.assertIsNone(rr.kept_daemon("new-version", [62500], []))

    def test_a_reaper_after_the_quit_stops_the_round_and_names_the_switch(self):
        problem = rr.kept_daemon("warm", [62500], [62491])
        self.assertIn("DEV reaper", problem)
        self.assertIn("62491", problem)
        self.assertIn("CMUX_DEV_KEEP_HELPERS=1", problem)

    def test_no_daemon_left_is_not_a_warm_round(self):
        self.assertIn("no acpmux daemon", rr.kept_daemon("update", [], []))

    def test_cold_ends_the_daemon_itself(self):
        self.assertIsNone(rr.kept_daemon("cold", [], [62491]))


class Launch(unittest.TestCase):
    """main() up to the first chat, with the app, the CLI and the process table stood in."""

    def run_main(self):
        launched = []

        def launch(app, config, env, scratch=None):
            launched.append(dict(env))
            raise SystemExit("stop after the launch")

        with mock.patch.object(rr.bp, "wipe_state"), mock.patch.object(rr.bm, "launch", launch), \
                mock.patch.object(rr.bm, "end_bundle"), mock.patch.object(rr.signal, "signal"):
            with self.assertRaises(SystemExit):
                rr.main(["--app", APP, "--modes", "warm", "--rounds", "1"])
        return launched

    def test_the_app_is_launched_keeping_its_helpers_in_the_benchs_own_acpmux_home(self):
        launched = self.run_main()
        self.assertEqual(launched[0].get("CMUX_DEV_KEEP_HELPERS"), "1")
        self.assertTrue(launched[0]["ACPMUX_HOME"].endswith("/acpmux"))


class FakeChatsHome(unittest.TestCase):
    def setUp(self):
        rpc = mock.patch.object(bm, "acpmux_rpc", side_effect=[
            {"id": bm.FAKE_AGENT_ID}, {"harnesses": {bm.FAKE_AGENT_ID: {}}},
        ])
        self.rpc = rpc.start()
        self.addCleanup(rpc.stop)

    def test_register_and_create_on_the_same_daemon_in_the_apps_home(self):
        app = mock.Mock(cli_path=f"{APP}/Contents/Resources/bin/cmux")
        script = "/Library/Application Support/agent.py"
        daemon = "/h/acpmux/acpmux.sock"
        with mock.patch.object(bm.FakeChats, "acpmux_socket", return_value=daemon) as lookup:
            chats = bm.FakeChats(app, APP, script, home="/h/acpmux")
        lookup.assert_called_once_with(APP, "/h/acpmux")
        self.assertEqual(self.rpc.call_args_list, [
            mock.call(daemon, "_acpmux/harness/add", {
                "id": bm.FAKE_AGENT_ID, "displayName": "Memory bench", "command": sys.executable,
                "args": [script], "protocol": "acp", "replace": True,
            }),
            mock.call(daemon, "_acpmux/harnesses", {}),
        ])
        with mock.patch.object(bm.subprocess, "run", return_value=mock.Mock(stdout='{"sessionId":"session"}')) as run:
            self.assertEqual(chats.new_session(1), "session")
        self.assertEqual(run.call_args.args[0][:3], [app.cli_path, "acp", "new"])
        self.assertEqual(run.call_args.kwargs["env"]["ACPMUX_SOCKET"], daemon)
        self.assertEqual(run.call_args.kwargs["env"]["ACPMUX_HOME"], "/h/acpmux")

    def test_a_caller_with_no_home_uses_the_selected_daemons_home(self):
        daemon = "/tmp/acpmux-501/a.sock"
        with mock.patch.object(bm.FakeChats, "acpmux_socket", return_value=daemon) as lookup, \
                mock.patch.object(bm, "acpmux_daemon_home", return_value="/h/derived") as home:
            chats = bm.FakeChats(mock.Mock(), APP, "/agent.py")
        lookup.assert_called_once_with(APP, None)
        home.assert_called_once_with(daemon)
        self.assertEqual(chats.env["ACPMUX_SOCKET"], daemon)
        self.assertEqual(chats.env["ACPMUX_HOME"], "/h/derived")

    def test_an_add_missing_from_the_live_catalog_stops_setup(self):
        self.rpc.side_effect = [{"id": bm.FAKE_AGENT_ID}, {"harnesses": {}}]
        with mock.patch.object(bm.FakeChats, "acpmux_socket", return_value="/h/acpmux/acpmux.sock"), \
                self.assertRaisesRegex(SystemExit, "bench-memory-fake missing from acpmux catalog"):
            bm.FakeChats(mock.Mock(), APP, "/agent.py", home="/h/acpmux")


if __name__ == "__main__":
    unittest.main()
