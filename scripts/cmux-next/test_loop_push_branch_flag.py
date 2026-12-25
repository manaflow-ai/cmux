#!/usr/bin/env python3
"""loop.py push takes the branch as `loop push BRANCH` or `loop push --branch BRANCH`, as warm-slot push does.

Two helpers in a row typed `loop push --branch lane/X` and got "unrecognized arguments" (2026-12-16).
Run: python3 scripts/cmux-next/test_loop_push_branch_flag.py
"""
import importlib.util
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


class PushBranchFlag(unittest.TestCase):
    def parse(self, *argv):
        return loop.build_parser().parse_args(["push", *argv])

    def test_flag_and_positional_parse(self):
        self.assertEqual(self.parse("--branch", "lane/x").branch_flag, "lane/x")
        self.assertEqual(self.parse("lane/x").branch, "lane/x")

    def test_sha_alone_is_refused_with_the_command(self):
        with self.assertRaises(SystemExit) as ctx:
            loop.cmd_push(self.parse("--sha", "a" * 40))
        self.assertIn("loop push --branch BRANCH --sha SHA", str(ctx.exception))

    def test_two_different_branches_are_refused(self):
        with self.assertRaises(SystemExit) as ctx:
            loop.cmd_push(self.parse("lane/a", "--branch", "lane/b"))
        self.assertIn("two branches", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
