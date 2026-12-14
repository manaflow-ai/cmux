#!/usr/bin/env python3
"""loop.py refresh_stable_from_shipped: a remote op run from a shipped loop-HASH.py refreshes the keep-warm agent's
stable loop.py, so a Mac whose stable copy predates refresh_stable_script still gets the current trim code.

A slot Mac, 2026-12-13: the agent ran a 09:24 copy without budget_profile's keep-newest pass; slot-a's cargo try/ sat at
25.8 GiB over a 6 GiB budget while the volume was 20 GiB free.
Run: python3 scripts/cmux-next/test_loop_stable_refresh.py
"""
import argparse
import importlib.util
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class StableRefreshFromShipped(unittest.TestCase):
    def setUp(self):
        self.calls = []
        saved = loop.refresh_stable_script
        self.addCleanup(setattr, loop, "refresh_stable_script", saved)
        loop.refresh_stable_script = lambda: self.calls.append(1) or "loop.py refreshed from slot-a origin/feat-cmux-next"

    def test_a_shipped_copy_running_a_remote_op_refreshes(self):
        args = argparse.Namespace(verb="remote", op="push")
        got = loop.refresh_stable_from_shipped(args, Path("/u/.cache/cmux-loop/loop-0123456789abcdef.py"))
        self.assertEqual(self.calls, [1])
        self.assertIn("refreshed", got)

    def test_the_stable_copy_or_a_local_verb_does_not(self):
        loop.refresh_stable_from_shipped(argparse.Namespace(verb="remote", op="keep-warm"),
                                         Path("/u/.cache/cmux-loop/loop.py"))
        loop.refresh_stable_from_shipped(argparse.Namespace(verb="push"),
                                         Path("/u/.cache/cmux-loop/loop-0123456789abcdef.py"))
        self.assertEqual(self.calls, [])

    def test_a_failing_refresh_never_fails_the_op(self):
        def boom():
            raise OSError("disk full")
        loop.refresh_stable_script = boom
        self.assertIsNone(loop.refresh_stable_from_shipped(argparse.Namespace(verb="remote", op="push"),
                                                           Path("/u/loop-0123456789abcdef.py")))


if __name__ == "__main__":
    unittest.main()
