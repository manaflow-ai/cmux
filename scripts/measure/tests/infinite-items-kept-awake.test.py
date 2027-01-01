#!/usr/bin/env python3
"""rest_chats pauses the chats acpmux keeps awake past its idle timer, so an item is a hibernated chat on any runner."""
import importlib.util
from pathlib import Path
import shutil
import types
import unittest
from unittest.mock import patch


BENCH = Path(__file__).resolve().parents[1] / "infinite-items.py"


def load():
    spec = importlib.util.spec_from_file_location("infinite_items", BENCH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Daemon:
    """An acpmux whose chats in `awake` still have an agent; one in `busy` refuses the pause."""

    def __init__(self, awake, busy=()):
        self.awake, self.busy, self.asked = set(awake), set(busy), []

    def __call__(self, _path, timeout=None):
        return self

    def call(self, method, params):
        assert method == "_acpmux/pause", method
        sid = params["sessionId"]
        self.asked.append(sid)
        if sid in self.busy:
            raise RuntimeError("session is not idle (turn): not paused")
        paused = sid in self.awake
        self.awake.discard(sid)
        return {"sessionId": sid, "paused": paused}

    def close(self):
        pass


class Kept(unittest.TestCase):
    def rest(self, daemon, prompt_s=None, idle_child_secs=5):
        bench = load()
        run = bench.Run(types.SimpleNamespace(root_dir=None, idle_child_secs=idle_child_secs), 4)
        self.addCleanup(shutil.rmtree, run.root, ignore_errors=True)
        run.sessions, run.drawn, run.prompt_s = ["a", "b", None, "c", "shown"], ["shown"], dict(prompt_s or {})
        with patch.object(bench, "Acp", daemon), patch.object(bench, "log"):
            run.rest_chats()
        return run

    def test_every_chat_but_the_drawn_one_is_put_to_rest(self):
        daemon = Daemon(awake={"a", "c", "shown"})
        run = self.rest(daemon, {"a": 3.1, "c": 0.2})
        self.assertEqual(daemon.awake, {"shown"})
        self.assertEqual(run.kept, {"paused": 2, "slow_wake": 1, "refused": 0})
        self.assertEqual(run.prompt_s, {})

    def test_a_chat_still_at_work_is_counted_not_hidden(self):
        run = self.rest(Daemon(awake={"a"}, busy={"b"}))
        self.assertEqual(run.kept, {"paused": 1, "slow_wake": 0, "refused": 1})

    def test_chats_meant_to_stay_awake_are_left_alone(self):
        daemon = Daemon(awake={"a", "b", "c"})
        self.rest(daemon, idle_child_secs=0)
        self.assertEqual(daemon.asked, [])

    def test_the_slow_wake_bound_is_acpmuxs(self):
        source = (BENCH.parents[2] / "cmux-tui/crates/acpmux/src/hub/idle_governor.rs").read_text()
        self.assertIn(f"SLOW_RESUME_THRESHOLD_MS: u64 = {int(load().SLOW_WAKE_S * 1000):_};", source)


if __name__ == "__main__":
    unittest.main()
