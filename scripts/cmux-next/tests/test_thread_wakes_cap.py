#!/usr/bin/env python3
"""thread_wakes.record never fills a disk: it refuses when the volume has less than `min_free` bytes, ends a
recording whose folder grows past `max_bytes`, and leaves nothing behind (cmux20-bench, 2026-11-23: a bench step
left the volume with 2 GiB free and failed the next ones).
Run: python3 -I scripts/cmux-next/tests/test_thread_wakes_cap.py (not a CI job)."""
from __future__ import annotations

import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import thread_wakes  # noqa: E402

GROW = [sys.executable, "-I", "-c",
        "import os,sys,time\n"
        "f=open(os.path.join(sys.argv[1],'big'),'wb')\n"
        "while True: f.write(b'x'*(1<<20)); f.flush(); time.sleep(0.01)\n"]


class Cap(unittest.TestCase):
    def test_a_recording_past_the_size_cap_is_ended_and_says_so(self):
        folder = tempfile.mkdtemp()
        try:
            started = time.monotonic()
            rc, log = thread_wakes._run_bounded(GROW + [folder], 60, watch=folder, max_bytes=8 << 20)
            self.assertEqual(rc, thread_wakes.OVER_SIZE)
            self.assertIn("over", log)
            self.assertLess(time.monotonic() - started, 30)
        finally:
            import shutil
            shutil.rmtree(folder, ignore_errors=True)

    def test_too_little_free_disk_refuses_before_recording(self):
        with mock.patch.object(thread_wakes, "free_bytes", return_value=5 << 30), \
                mock.patch.object(thread_wakes, "_run_bounded") as run:
            got = thread_wakes.record(1, 5, min_free=30 << 30)
        self.assertIn("free", got["error"])
        run.assert_not_called()

    def test_the_floor_is_the_size_cap_above_the_workers_hard_floor(self):
        # cmux20-bench 2026-12-02: the only bench host holds 15-37 GiB free between steps, so a 30 GiB floor refused
        # every trace there ("only 3 GiB free ... not recorded"). A trace writes at most MAX_BYTES (the size watch
        # ends it there), so it needs that much above the 10 GiB a fleet worker keeps free (disk-policy hard_bytes).
        self.assertEqual(thread_wakes.MIN_FREE, thread_wakes.MAX_BYTES + thread_wakes.WORKER_HARD_FLOOR)
        with mock.patch.object(thread_wakes, "free_bytes", return_value=20 << 30), \
                mock.patch.object(thread_wakes, "_run_bounded", return_value=(1, "")) as run:
            thread_wakes.record(1, 5)
        run.assert_called_once()
        with mock.patch.object(thread_wakes, "free_bytes", return_value=13 << 30), \
                mock.patch.object(thread_wakes, "_run_bounded") as run:
            got = thread_wakes.record(1, 5)
        self.assertIn("free", got["error"])
        run.assert_not_called()

    def test_the_trace_goes_to_the_roomiest_scratch_root(self):
        # A fleet step's TMPDIR is /tmp/cbw-<hash>, a 3.8 GiB disk image (cmux20-bench 2026-12-02: "only 3 GiB free
        # ... not recorded" with 26 GiB free on the data volume). The trace goes where there is room.
        small, roomy = tempfile.mkdtemp(), tempfile.mkdtemp()
        made = []
        real = tempfile.mkdtemp

        def mkdtemp(*a, **k):
            made.append(real(*a, **k))
            return made[-1]
        try:
            with mock.patch.object(thread_wakes, "free_bytes",
                                   side_effect=lambda path: (3 << 30) if path == small else (26 << 30)), \
                    mock.patch.object(thread_wakes.tempfile, "gettempdir", return_value=small), \
                    mock.patch.dict(os.environ, {"CI_SHARED_CACHE_DIR": roomy}), \
                    mock.patch.object(thread_wakes.tempfile, "mkdtemp", side_effect=mkdtemp), \
                    mock.patch.object(thread_wakes, "_run_bounded", return_value=(1, "")) as run:
                got = thread_wakes.record(1, 5)
            run.assert_called_once()
            self.assertNotIn("free", got.get("error", ""))
            self.assertEqual(os.path.dirname(made[0]), roomy)
        finally:
            import shutil
            shutil.rmtree(small, ignore_errors=True)
            shutil.rmtree(roomy, ignore_errors=True)

    def test_nothing_is_left_after_an_oversize_recording(self):
        made = []
        real = tempfile.mkdtemp

        def mkdtemp(*a, **k):
            made.append(real(*a, **k))
            return made[-1]

        def grow(command, timeout, watch=None, max_bytes=None):
            open(os.path.join(watch, "big"), "wb").write(b"x" * 1024)
            return thread_wakes.OVER_SIZE, "over the size cap"

        with mock.patch.object(thread_wakes.tempfile, "mkdtemp", side_effect=mkdtemp), \
                mock.patch.object(thread_wakes, "_run_bounded", side_effect=grow), \
                mock.patch.object(thread_wakes, "free_bytes", return_value=100 << 30):
            got = thread_wakes.record(1, 5)
        self.assertIn("size", got["error"])
        self.assertFalse(os.path.exists(made[0]))

    def test_a_trace_is_at_most_forty_seconds(self):
        with mock.patch.object(thread_wakes, "free_bytes", return_value=100 << 30), \
                mock.patch.object(thread_wakes, "_run_bounded", return_value=(1, "")) as run:
            thread_wakes.record(1, 600)
        self.assertIn("40s", run.call_args.args[0])


if __name__ == "__main__":
    unittest.main()
