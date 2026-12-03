#!/usr/bin/env python3
"""rust-live.py starts a just-built daemon's first exec (its macOS malware scan) the moment cargo places the
binary, and the swap waits for that run instead of paying the scan itself. A shell script plays the binary:
it records each run, so the test sees the prewarm run once, by inode, through the generation folder's hard
link. No cmux build is needed."""
import importlib.util
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_live", ROOT / "scripts/cmux-next/rust-live.py")
rust_live = importlib.util.module_from_spec(spec)
sys.modules["rust_live"] = rust_live
spec.loader.exec_module(rust_live)


def write_binary(path: Path, log: Path) -> None:
    """A new file at `path` the way cargo places one: written elsewhere, then linked in (a new inode)."""
    staged = path.with_name(path.name + ".tmp")
    staged.write_text(f"#!/bin/sh\necho \"$@\" >> {log}\n")
    staged.chmod(0o755)
    path.unlink(missing_ok=True)
    os.link(staged, path)
    staged.unlink()


class PrewarmTest(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.log = self.dir / "runs.log"
        self.bin = self.dir / "cmux-tui"
        write_binary(self.bin, self.log)
        self.addCleanup(shutil.rmtree, self.dir, True)

    def runs(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_a_new_binary_runs_once_and_the_swap_waits_for_that_run(self):
        prewarm = rust_live.Prewarm()
        done = threading.Event()
        watcher = threading.Thread(target=prewarm.watch, args=([self.bin], done))
        watcher.start()
        time.sleep(0.1)
        self.assertEqual(self.runs(), [], "the binary from before the build is not run")
        write_binary(self.bin, self.log)  # cargo places the new build
        deadline = time.monotonic() + 5
        while not self.runs() and time.monotonic() < deadline:
            time.sleep(0.02)
        done.set()
        watcher.join(5)
        self.assertEqual(self.runs(), ["--version"])
        # rust-live's fetch hard-links the build into its generation folder: the same file.
        linked = self.dir / "gen" / "cmux-tui"
        linked.parent.mkdir()
        os.link(self.bin, linked)
        self.assertEqual(prewarm.first_exec(linked), "prewarmed")
        self.assertEqual(self.runs(), ["--version"], "the swap did not run it again")
        self.assertEqual(prewarm.runs, {})

    def test_an_unchanged_binary_gets_its_first_exec_at_swap(self):
        prewarm = rust_live.Prewarm()
        done = threading.Event()
        watcher = threading.Thread(target=prewarm.watch, args=([self.bin], done))
        watcher.start()
        time.sleep(0.1)
        done.set()
        watcher.join(5)
        self.assertEqual(self.runs(), [])
        self.assertEqual(prewarm.first_exec(self.bin), "at swap")
        self.assertEqual(self.runs(), ["--version"])


if __name__ == "__main__":
    unittest.main()
