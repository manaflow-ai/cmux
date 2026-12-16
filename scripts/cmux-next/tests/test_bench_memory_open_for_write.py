#!/usr/bin/env python3
"""The idle disk census names the files each process writes (goal idle-gpu-disk).

A Mac idle run read the acpmux daemon writing 15 MB/h with 10 idle agents while the census, which walked only
the scratch HOME and the account's cmux folders, saw no daemon file change: the writes landed outside those
roots or in files deleted before the window ended. The census now walks the whole scratch (HOME and TMPDIR)
and `/tmp/acpmux-<uid>`, and lists the regular files each process holds open for writing (`lsof -F patn`)."""

from __future__ import annotations

import contextlib
import ctypes
import io
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
if sys.platform == "darwin":
    import bench_memory as bm  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import bench_memory as bm  # noqa: E402

LSOF = "\n".join([
    "p110",
    "fcwd", "ar", "tDIR", "n/tmp/scratch/home",
    "f3", "aw", "tREG", "n/tmp/scratch/home/.acpmux/daemon.log",
    "f4", "au", "tREG", "n/tmp/scratch/tmp/acpmux/spool.db-wal",
    "f5", "ar", "tREG", "n/tmp/scratch/home/.acpmux/config.toml",
    "f6", "au", "tunix", "n->0x1234",
    "p100",
    "f7", "au", "tREG", "n/tmp/scratch/home/Library/state/workspace-registry.sqlite3-wal",
    "f8", "aw", "tREG", "n/tmp/scratch/home/.acpmux/daemon.log",
    "p999",
    "f3", "aw", "tREG", "n/elsewhere/not-ours.log",
    "",
])


class OpenForWrite(unittest.TestCase):
    def test_lists_regular_files_open_for_writing_by_kind(self):
        got = bm.parse_open_for_write(LSOF, {110: "acpmux-daemon", 100: "app"})
        self.assertEqual(got, {
            "acpmux-daemon": ["/tmp/scratch/home/.acpmux/daemon.log", "/tmp/scratch/tmp/acpmux/spool.db-wal"],
            "app": ["/tmp/scratch/home/.acpmux/daemon.log",
                    "/tmp/scratch/home/Library/state/workspace-registry.sqlite3-wal"],
        })

    def test_no_processes_runs_nothing(self):
        with mock.patch.object(bm.subprocess, "run") as run:
            self.assertEqual(bm.open_for_write({}), {})
        run.assert_not_called()

    def test_lsof_failure_reads_empty(self):
        with mock.patch.object(bm.subprocess, "run", side_effect=OSError("no lsof")):
            self.assertEqual(bm.open_for_write({110: "acpmux-daemon"}), {})


class Roots(unittest.TestCase):
    def test_roots_cover_the_whole_scratch(self):
        with tempfile.TemporaryDirectory() as scratch:
            home = os.path.join(scratch, "home")
            os.makedirs(os.path.join(home, "Library"))
            os.makedirs(os.path.join(scratch, "tmp"))
            with mock.patch.object(bm, "STORE_HOME", home), mock.patch.object(bm, "saved_state_dir", return_value=None):
                roots = bm.store_roots("/nonexistent/cmux.app")
            real = os.path.realpath(scratch)
            # The scratch, or a root above it (a TMPDIR under /tmp/acpmux-<uid>), is walked: TMPDIR's files too.
            self.assertTrue(any(real == root or real.startswith(root + os.sep) for root in roots), roots)
            self.assertNotIn(os.path.realpath(home), roots)  # nested in the scratch: walked once


class DaemonLogs(unittest.TestCase):
    def test_archives_the_sampled_dev_daemon_logs_once(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scratch = root / "scratch" / "home"
            saved = root / "real-home" / "Library" / "Application Support" / "cmux-next" / "tags" / "bench" / "tui"
            scratch_log = scratch / ".acpmux" / "daemon.log"
            app_log = root / "real-home" / ".acpmux" / "builds" / "bench" / "daemon.log"
            chief_log = root / "real-home" / ".cmux" / "chief" / "isolated" / "bench" / "acpmux" / "daemon.log"
            shared_log = root / "real-home" / ".acpmux" / "daemon.log"
            for path in (scratch_log, app_log, chief_log, shared_log):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f"{path.parent.name} woke cause=test\n")
            sample = {"files_written": {"open_for_write": {
                "acpmux-daemon": [str(p) for p in (scratch_log, app_log, chief_log, shared_log)],
            }}}
            out = root / "report.json"
            printed = io.StringIO()
            with mock.patch.object(bm, "STORE_HOME", str(scratch)), \
                    mock.patch.object(bm, "saved_state_dir", return_value=str(saved)), \
                    mock.patch("pwd.getpwuid", return_value=mock.Mock(pw_dir=str(root / "real-home"))), \
                    contextlib.redirect_stdout(printed):
                bm.keep_daemon_logs("unimportant.app", str(out), samples=[sample, sample])
            archived = [p.read_text() for p in (root / "acpmux-logs").iterdir()]
            self.assertCountEqual(archived, [p.read_text() for p in (scratch_log, app_log, chief_log)])
            self.assertIn('"woke": 3', printed.getvalue())


class RewrittenInPlace(unittest.TestCase):
    """A Mac launch window read the app writing 107 MB/h with the ad blocker on or off while files_written named
    17 KB: a write through a mapping (or a same-second rewrite) moves no mtime. The census digests the files each
    process holds open for writing at both ends and names the ones whose bytes changed."""

    def test_names_a_file_whose_bytes_changed_without_its_mtime(self):
        with tempfile.TemporaryDirectory() as d:
            mapped, still = os.path.join(d, "BrowserMetrics.pma"), os.path.join(d, "still.db")
            for path in (mapped, still):
                with open(path, "wb") as f:
                    f.write(b"a" * 4096)
            before = bm.file_digests([mapped, still, os.path.join(d, "gone")])
            st = os.stat(mapped)
            with open(mapped, "r+b") as f:
                f.write(b"b" * 16)
            os.utime(mapped, ns=(st.st_atime_ns, st.st_mtime_ns))  # as a mapped page-out leaves it
            got = bm.rewritten_in_place(before, bm.file_digests(before))
        self.assertEqual(got, [{"path": mapped, "bytes": 4096, "grew": 0, "mtime_moved": False}])

    def test_skips_files_over_the_limit(self):
        with tempfile.NamedTemporaryFile() as f:
            f.write(b"x" * 10)
            f.flush()
            self.assertEqual(bm.file_digests([f.name], limit=5), {})

    def test_held_paths_are_listed_once(self):
        self.assertEqual(bm.held_paths({"app": ["/b", "/a"], "acpmux-daemon": ["/a"]}), ["/a", "/b"])


class DarwinUserDirs(unittest.TestCase):
    def test_roots_include_the_cmux_entries_of_the_per_user_cache_dir(self):
        with tempfile.TemporaryDirectory() as cache:
            os.makedirs(os.path.join(cache, "com.cmuxterm.app.debug.perfidle", "com.apple.metal"))
            os.makedirs(os.path.join(cache, "com.apple.Safari"))
            with mock.patch.object(bm, "STORE_HOME", None), mock.patch.object(bm, "saved_state_dir", return_value=None), \
                    mock.patch.object(bm, "darwin_user_dirs", return_value=[cache]):
                roots = bm.store_roots("/nonexistent/cmux.app")
            def walked(path):  # a root, or under one (TMPDIR may sit under /tmp/acpmux-<uid>, a root itself)
                real = os.path.realpath(path)
                return any(real == root or real.startswith(root + os.sep) for root in roots)
            self.assertTrue(walked(os.path.join(cache, "com.cmuxterm.app.debug.perfidle")), roots)
            if not walked(cache):
                self.assertFalse(walked(os.path.join(cache, "com.apple.Safari")), roots)

    def test_getconf_failure_reads_empty(self):
        with mock.patch.object(bm.subprocess, "run", side_effect=OSError("no getconf")):
            self.assertEqual(bm.darwin_user_dirs(), [])


class FsUsageTests(unittest.TestCase):
    def test_a_mapped_files_page_outs_count_as_device_writes(self):
        trace = "\n".join([
            "16:40:01.000  PgOut[A]  D=0x00000001  B=0x10000  /dev/disk3s5  /Users/x/.cmux/state.db  0.000100 W cmux.19487",
            "16:40:02.000  WrData[A]  D=0x00000002  B=0x2000  /dev/disk3s5  /Users/x/.cmux/log  0.000100 W cmux.19487",
            "16:40:03.000  write  F=5  B=0x100  0.000010  cmux.19487",
        ]) + "\n"
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
            f.write(trace)
        done = mock.MagicMock()
        with mock.patch.object(bm.subprocess, "run"):
            got = bm.FsUsage(done, f.name).finish(3600)
        by_call = {row["call"]: row for row in got["device"]}
        self.assertEqual(by_call["PgOut"]["bytes"], 0x10000)
        self.assertEqual(by_call["PgOut"]["process"], "cmux")
        self.assertIn("state.db", by_call["PgOut"]["path"])
        self.assertEqual(by_call["WrData"]["bytes"], 0x2000)

    def test_empty_trace_is_reported_as_untrusted(self):
        with tempfile.NamedTemporaryFile("w", suffix=".txt") as f:
            done = mock.MagicMock()
            done.returncode = 1
            with mock.patch.object(bm.subprocess, "run"):
                got = bm.FsUsage(done, f.name).finish(3600)
        self.assertFalse(got["traced"])
        self.assertEqual(got["reason"], "fs_usage produced no parseable write events")
        self.assertEqual(got["exit_code"], 1)
        self.assertEqual(got["device_mb_per_h"], 0.0)


if __name__ == "__main__":
    unittest.main()
