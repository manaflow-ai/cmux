#!/usr/bin/env python3
"""loop.py push: the git push to a slot runs in its own process group, ended whole on timeout; a push with no common
history (a whole-repo pack) is counted first and never built.

An agent Mac, 2026-12-12: `loop push ... --host H --slot a` held `git push --force` at 3.7 GB RSS after 11 min,
no bound, from a blob:none worktree.
Run: python3 scripts/cmux-next/test_loop_push_bound.py
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", HERE.parents[1] / "tests" / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)


class RunGroup(unittest.TestCase):
    def test_timeout_kills_the_grandchild_too(self):
        with tempfile.TemporaryDirectory() as d:
            pidfile = Path(d) / "pid"
            # A shell that starts a long sleep (like git starting pack-objects) and waits on it.
            script = f"sleep 300 & echo $! > {pidfile}; wait"
            t0 = time.monotonic()
            with self.assertRaises(subprocess.TimeoutExpired):
                loop.run_group(["/bin/sh", "-c", script], timeout=1)
            self.assertLess(time.monotonic() - t0, 10)
            pid = int(pidfile.read_text())
            self.assertTrue(process_gone.died(pid, within=2.5), "the grandchild outlived the timeout")

    def test_output_and_stdin_pass_through(self):
        got = loop.run_group(["/bin/cat"], timeout=10, stdin="abc\n")
        self.assertEqual((got.returncode, got.stdout), (0, "abc\n"))


def git(repo, *args, env=None):
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          env=env).stdout.strip()


class ObjectsToSend(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                        GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
        self.src, self.slot = root / "src", root / "slot"
        subprocess.run(["git", "init", "-q", str(self.src)], check=True, env=self.env)
        for i in range(30):
            (self.src / f"f{i}").write_text(str(i))
        git(self.src, "add", "-A", env=self.env)
        git(self.src, "commit", "-qm", "base", env=self.env)
        self.base = git(self.src, "rev-parse", "HEAD", env=self.env)
        subprocess.run(["git", "clone", "-q", "--bare", str(self.src), str(self.slot)], check=True, env=self.env)
        (self.src / "f0").write_text("edit")
        git(self.src, "commit", "-qam", "edit", env=self.env)
        self.head = git(self.src, "rev-parse", "HEAD", env=self.env)

    def tearDown(self):
        self.tmp.cleanup()

    def test_a_slot_with_the_base_gets_only_the_edit(self):
        n = loop.objects_to_send(self.src, self.head, str(self.slot), self.env)
        self.assertEqual(n, 3)   # commit, root tree, one blob

    def test_a_slot_with_no_common_history_counts_the_whole_repo(self):
        empty = Path(self.tmp.name) / "empty"
        subprocess.run(["git", "init", "-q", "--bare", str(empty)], check=True, env=self.env)
        n = loop.objects_to_send(self.src, self.head, str(empty), self.env)
        self.assertEqual(n, 2 + 2 + 31)   # two commits, two trees, 30 blobs + the edit

    def test_an_unreachable_slot_is_unknown_not_a_refusal(self):
        self.assertIsNone(loop.objects_to_send(self.src, self.head, str(Path(self.tmp.name) / "nope"), self.env))


if __name__ == "__main__":
    unittest.main()
