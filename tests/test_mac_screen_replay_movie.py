#!/usr/bin/env python3
"""scripts/measure/mac-screen-replay-nightly.py: the test movie on a Mac with no ffmpeg.

With no ffmpeg the replay used to stop with "no ffmpeg on this Mac" and report nothing; it now builds
scripts/measure/screen-share-test-movie.swift with the Mac's swiftc and writes the same size, rate and length.
With ffmpeg it still uses ffmpeg first.

Run: python3 tests/test_mac_screen_replay_movie.py
"""
from __future__ import annotations

import importlib.util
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
        self.assertIsNone(replay.retry_tab({"ok": True, "tab": "t", "decode_present_ms": {"p50": 9}}))
        self.assertEqual(replay.retry_tab({"ok": False, "tab": "t", "frames_presented": 0}), "t")
        self.assertEqual(replay.retry_tab({"ok": True, "store_tab": "s", "decode_present_ms": None}), "s")
        self.assertIsNone(replay.retry_tab({"ok": False, "error": "no app"}))


if __name__ == "__main__":
    unittest.main()
