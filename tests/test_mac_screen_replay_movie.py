#!/usr/bin/env python3
"""scripts/measure/mac-screen-replay-nightly.py: the test movie on a Mac with no ffmpeg.

With no ffmpeg the replay used to stop with "no ffmpeg on this Mac" and report nothing; it now builds
scripts/measure/screen-share-test-movie.swift with the Mac's swiftc and writes the same size, rate and length.
With ffmpeg it still uses ffmpeg first.

Run: python3 tests/test_mac_screen_replay_movie.py
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("mac_screen_replay_nightly", ROOT / "scripts/measure/mac-screen-replay-nightly.py")
replay = importlib.util.module_from_spec(spec)
spec.loader.exec_module(replay)


class NoFfmpegMovieTest(unittest.TestCase):
    def setUp(self) -> None:
        self.work = Path(tempfile.mkdtemp())

    def test_swift_source_exists_and_takes_the_ffmpeg_movies_shape(self) -> None:
        self.assertTrue(replay.SWIFT_MOVIE.is_file())
        out = self.work / "m.mp4"
        build, encode = replay.swift_movie_argvs(self.work, out)
        self.assertEqual(build[:3], ["xcrun", "swiftc", "-O"])
        self.assertIn(str(replay.SWIFT_MOVIE), build)
        self.assertEqual(encode[0], build[-1])
        self.assertEqual(encode[1:], [str(out), "1920", "1080", str(replay.TEST_FPS), str(replay.TEST_SECONDS)])

    def test_no_ffmpeg_builds_and_runs_the_avfoundation_encoder(self) -> None:
        calls = []

        def fake_run(argv, **kwargs):
            calls.append(argv)
            if argv[0] != "xcrun":
                Path(argv[1]).write_bytes(b"mp4")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(replay.shutil, "which", return_value=None), \
                mock.patch.object(replay.os, "access", return_value=False), \
                mock.patch.object(replay.subprocess, "run", side_effect=fake_run):
            movie = replay.make_movie(self.work)
        self.assertEqual(movie.name, replay.SWIFT_TEST_MOVIE)
        self.assertTrue(movie.is_file())
        self.assertEqual([c[0] for c in calls], ["xcrun", str(self.work / "screen-share-test-movie")])

    def test_encoder_failure_names_its_last_line(self) -> None:
        failed = subprocess.CompletedProcess([], 1, "", "warning\nswiftc: error: no such SDK\n")
        with mock.patch.object(replay.shutil, "which", return_value=None), \
                mock.patch.object(replay.os, "access", return_value=False), \
                mock.patch.object(replay.subprocess, "run", return_value=failed):
            with self.assertRaisesRegex(RuntimeError, "AVFoundation test movie failed: swiftc: error: no such SDK"):
                replay.make_movie(self.work)

    def test_ffmpeg_still_comes_first(self) -> None:
        calls = []

        def fake_run(argv, **kwargs):
            calls.append(argv)
            return subprocess.CompletedProcess(argv, 0, b"", b"")

        with mock.patch.object(replay.shutil, "which", return_value="/usr/bin/ffmpeg"), \
                mock.patch.object(replay.subprocess, "run", side_effect=fake_run):
            movie = replay.make_movie(self.work)
        self.assertEqual(movie.name, replay.TEST_MOVIE)
        self.assertEqual(calls[0][0], "/usr/bin/ffmpeg")


class TabReadTest(unittest.TestCase):
    """A Screen Sharing open that names no tab still replays, into the tab the app picks."""

    def test_named_tab_is_passed(self) -> None:
        self.assertEqual(replay.tab_from('{"tab": "t-1"}'), "t-1")
        argv = replay.replay_argv("cmux", "t-1", Path("/m.mp4"), "120")
        self.assertEqual(argv[1:5], ["app", "mac-screen-replay", "--tab", "t-1"])

    def test_no_tab_replays_without_one(self) -> None:
        for out in ("", "{}", '{"ok": true}', "not json", "[]"):
            self.assertIsNone(replay.tab_from(out))
        argv = replay.replay_argv("cmux", None, Path("/m.mp4"), "120")
        self.assertNotIn("--tab", argv)
        self.assertEqual(argv[-5:], ["--path", "/m.mp4", "--frames", "120", "--json"])

    def test_tail_keeps_both_streams(self) -> None:
        proc = subprocess.CompletedProcess([], 0, '{"ok":true}\n', "warn\nrefused: no window\n")
        self.assertEqual(replay.tail(proc), 'stderr=warn refused: no window stdout={"ok":true}')
        self.assertEqual(replay.tail(subprocess.CompletedProcess([], 0, "", "")), "no output")


    def test_retry_only_a_replay_that_missed_glass(self) -> None:
        self.assertEqual(replay.retry_tabs({"ok": True, "tab": "t", "decode_present_ms": {"p50": 9}}), [])
        self.assertEqual(replay.retry_tabs({"ok": False, "tab": "t", "frames_presented": 0}), ["t"])
        self.assertEqual(replay.retry_tabs({"ok": True, "store_tab": "s", "decode_present_ms": None}), ["s"])
        self.assertEqual(replay.retry_tabs({"ok": False, "error": "no app"}), [])

    def test_retry_focuses_the_store_tab_before_the_page_key(self) -> None:
        # A fleet Mac, 2026-11-30 07:30Z: `tab local-page:mac-screen:UUID focus` -> "no tab matches"; tab.focus takes tab_...
        got = replay.retry_tabs({"ok": False, "tab": "local-page:mac-screen:e98f", "store_tab": "tab_10df",
                                 "frames_presented": 0})
        self.assertEqual(got, ["tab_10df", "local-page:mac-screen:e98f"])

    def test_window_tab_picks_a_tab_with_a_window(self) -> None:
        rows = {"tabs": [{"tab": "a", "window_id": None}, {"tab": "b", "window_id": 41}]}
        self.assertEqual(replay.window_tab(json.dumps(rows)), "b")
        self.assertIsNone(replay.window_tab(json.dumps({"tabs": [{"tab": "a", "window_id": None}]})))
        self.assertIsNone(replay.window_tab("not json"))

    def test_diag_keeps_why_a_window_got_no_present_time(self) -> None:
        got = replay.diag(json.dumps({"tabs": [{"tab": "b", "window_id": 41, "window_occluded": True, "x": 1}]}))
        self.assertEqual(got[0]["window_occluded"], True)
        self.assertNotIn("x", got[0])


class LaunchEnvTest(unittest.TestCase):
    """A private NIGHTLY replay must disable Sparkle auto-update so the updater never quits the app mid-replay."""

    def test_launch_values_disable_auto_update(self) -> None:
        values = replay.launch_values("/tmp/c.sock", Path("/tmp/state"), Path("/tmp/cmux-next.json"))
        self.assertEqual(values["CMUX_DISABLE_AUTO_UPDATE"], "1")
        self.assertEqual(values["CMUX_NEXT_ALLOW_SECOND_INSTANCE"], "1")
        self.assertEqual(values["CMUX_NEXT_NO_ACTIVATE"], "1")


class SparkleSuppressionTest(unittest.TestCase):
    """Private NIGHTLY launches must disable Sparkle via both CMUX_DISABLE_AUTO_UPDATE and NSUserDefaults args."""

    @staticmethod
    def _load(name: str, rel: str):
        spec = importlib.util.spec_from_file_location(name, ROOT / rel)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def _assert_suppressed(self, values: dict[str, str], cmd: list[str]) -> None:
        self.assertEqual(values.get("CMUX_DISABLE_AUTO_UPDATE"), "1")
        self.assertIn("CMUX_DISABLE_AUTO_UPDATE=1", cmd)
        self.assertIn("--args", cmd)
        args = cmd[cmd.index("--args") + 1:]
        for key in ("-SUEnableAutomaticChecks", "-SUAutomaticallyUpdate"):
            self.assertIn(key, args)
            idx = args.index(key)
            self.assertEqual(args[idx + 1], "NO")

    def test_mac_screen_replay_nightly_suppresses_sparkle(self) -> None:
        work = Path("/tmp/w")
        values = replay.launch_values("/tmp/w/control.sock", work / "state", work / "cmux-next.json")
        cmd = replay.launch_command(work / "cmux NIGHTLY.app", values)
        self._assert_suppressed(values, cmd)

    def test_accounts_nightly_launch_suppresses_sparkle(self) -> None:
        mod = self._load("accounts_nightly_launch", "scripts/measure/accounts-nightly-launch.py")
        work = Path("/tmp/w")
        values = mod.launch_values("/tmp/w/control.sock", work / "state", work / "cmux-next.json")
        cmd = mod.launch_command(work / "cmux NIGHTLY.app", values)
        self._assert_suppressed(values, cmd)
        args = cmd[cmd.index("--args") + 1:]
        self.assertEqual(args[:2], ["--cloud-backend", "prod"])

    def test_crash_notice_nightly_suppresses_sparkle(self) -> None:
        mod = self._load("crash_notice_nightly", "scripts/measure/crash-notice-nightly.py")
        work = Path("/tmp/w")
        values = mod.Launch.launch_values("/tmp/w/control.sock", work)
        cmd = mod.Launch.launch_command(work / "cmux NIGHTLY.app", values)
        self._assert_suppressed(values, cmd)


class DetachMountTest(unittest.TestCase):
    """DMG detach must retry transient macOS Resource busy errors and fall back to -force."""

    def test_detach_retries_busy_then_succeeds(self) -> None:
        calls: list[list[str]] = []
        sleeps: list[float] = []
        rcs = [16, 16, 0]

        def fake_run(cmd, capture_output=True, timeout=30):
            calls.append(list(cmd))
            return type("P", (), {"returncode": rcs[len(calls) - 1]})()

        ok = replay.detach_mount(Path("/tmp/m"), attempts=5, base_delay=0.5, runner=fake_run, sleeper=sleeps.append)
        self.assertTrue(ok)
        self.assertEqual(calls, [
            ["hdiutil", "detach", "/tmp/m"],
            ["hdiutil", "detach", "/tmp/m"],
            ["hdiutil", "detach", "/tmp/m"],
        ])
        self.assertEqual(sleeps, [0.5, 1.0])

    def test_detach_uses_force_on_final_attempt(self) -> None:
        calls: list[list[str]] = []
        sleeps: list[float] = []
        rcs = [16, 16, 0]

        def fake_run(cmd, capture_output=True, timeout=30):
            calls.append(list(cmd))
            return type("P", (), {"returncode": rcs[len(calls) - 1]})()

        ok = replay.detach_mount(Path("/tmp/m"), attempts=3, base_delay=0.25, runner=fake_run, sleeper=sleeps.append)
        self.assertTrue(ok)
        self.assertEqual(calls[-1], ["hdiutil", "detach", "-force", "/tmp/m"])
        self.assertEqual(sleeps, [0.25, 0.5])

    def test_detach_returns_false_when_all_attempts_fail(self) -> None:
        calls: list[list[str]] = []

        def fake_run(cmd, capture_output=True, timeout=30):
            calls.append(list(cmd))
            return type("P", (), {"returncode": 16})()

        ok = replay.detach_mount(Path("/tmp/m"), attempts=3, base_delay=0.1, runner=fake_run, sleeper=lambda _: None)
        self.assertFalse(ok)
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[-1], ["hdiutil", "detach", "-force", "/tmp/m"])

    def test_accounts_nightly_launch_exposes_detach_mount(self) -> None:
        mod = SparkleSuppressionTest._load("accounts_nightly_launch_detach", "scripts/measure/accounts-nightly-launch.py")
        calls: list[list[str]] = []

        def fake_run(cmd, capture_output=True, timeout=30):
            calls.append(list(cmd))
            return type("P", (), {"returncode": 0})()

        self.assertTrue(mod.detach_mount(Path("/tmp/m"), runner=fake_run, sleeper=lambda _: None))
        self.assertEqual(calls, [["hdiutil", "detach", "/tmp/m"]])


if __name__ == "__main__":
    unittest.main()
