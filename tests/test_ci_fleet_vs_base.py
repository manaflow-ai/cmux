#!/usr/bin/env python3
"""scripts/ci/fleet_vs_base.py: both fleet steps start together and only the head's new failing tests are its own."""
from __future__ import annotations

import importlib.util
import io
import subprocess
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("fleet_vs_base", ROOT / "scripts/ci/fleet_vs_base.py")
fvb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fvb)
REDS = fvb.load_test_reds()

BASE = "a" * 40
HEAD = "b" * 40


def swift_log(failed: list[str], passed: list[str]) -> str:
    lines = [f'✔ Test {name}() passed after 0.001 seconds.' for name in passed]
    lines += [f'✘ Test {name}() recorded an issue at X.swift:1:1: Expectation failed' for name in failed]
    lines += [f'✘ Test {name}() failed after 0.002 seconds with 1 issue.' for name in failed]
    n = len(failed) + len(passed)
    lines.append(f'✘ Test run with {n} tests in 1 suite failed after 0.1 seconds with {len(failed)} issues.'
                 if failed else f'✔ Test run with {n} tests in 1 suite passed after 0.1 seconds.')
    return "\n".join(lines) + "\n"


class FakeProc:
    def __init__(self, code: int):
        self.code = code

    def wait(self):
        return self.code


class FakePopen:
    """Writes each side's log as the step would and records that both were started before either was waited on."""

    def __init__(self, logs: dict[str, tuple[int, str]]):
        self.logs, self.started = logs, []

    def __call__(self, argv, stdout, stderr):
        side = "base" if argv[argv.index("--ref") + 1] == BASE else "head"
        self.started.append((side, argv))
        code, text = self.logs[side]
        stdout.write(text.encode("utf-8"))
        return FakeProc(code)


class FleetVsBaseTest(unittest.TestCase):
    def run_main(self, logs, extra=("--step", "package-test-lane", "--arg=CmuxNextSidebarTests")):
        popen = FakePopen(logs)
        with tempfile.TemporaryDirectory() as out, \
                mock.patch.object(fvb, "resolve", return_value=(BASE, HEAD)), \
                mock.patch.dict(fvb.os.environ, {"CMUX_CI": "cmux-ci"}):
            stdout, stderr = io.StringIO(), io.StringIO()
            with redirect_stdout(stdout), redirect_stderr(stderr):
                code = fvb.main(["--out", out, "--", *extra], popen=popen)
            self.assertTrue((Path(out) / "base.log").exists() and (Path(out) / "head.log").exists())
        return code, stdout.getvalue(), popen

    def test_both_sides_start_together_with_no_supersede(self):
        code, _, popen = self.run_main({"base": (0, swift_log([], ["a"])), "head": (0, swift_log([], ["a"]))})
        self.assertEqual(code, 0)
        self.assertEqual(sorted(side for side, _ in popen.started), ["base", "head"])
        for _, argv in popen.started:
            self.assertEqual(argv[:2], ["cmux-ci", "run"])
            self.assertIn("--no-supersede", argv)
            self.assertEqual(argv[-3:], ["--step", "package-test-lane", "--arg=CmuxNextSidebarTests"])

    def test_shared_base_reds_are_not_the_heads(self):
        # cmux#64304's shape: the head fails the same suites the base fails, so it adds no red.
        code, out, _ = self.run_main({"base": (1, swift_log(["pinnedLikeRegular", "motion"], ["a"])),
                                      "head": (1, swift_log(["pinnedLikeRegular", "motion"], ["a", "newOne"]))})
        self.assertEqual(code, 0, out)
        self.assertIn("no new failure", out)
        self.assertIn("also fail at the base aaaaaaaaaaaa: 2", out)

    def test_a_failure_only_at_the_head_is_named(self):
        code, out, _ = self.run_main({"base": (1, swift_log(["motion"], ["readsInsetOnce"])),
                                      "head": (1, swift_log(["motion", "readsInsetOnce"], []))})
        self.assertEqual(code, 1, out)
        self.assertIn("new at the head", out)
        self.assertIn("readsInsetOnce", out)

    def test_a_base_only_failure_is_reported_as_fixed(self):
        code, out, _ = self.run_main({"base": (1, swift_log(["motion"], [])), "head": (0, swift_log([], ["motion"]))})
        self.assertEqual(code, 0, out)
        self.assertIn("head green", out)
        self.assertIn("fail only at the base aaaaaaaaaaaa (fixed or not run at the head): 1: motion()", out)

    def test_a_red_with_no_test_is_no_verdict(self):
        code, out, _ = self.run_main({"base": (0, "ok\n"), "head": (1, "error: could not reach the controller\n")})
        self.assertEqual(code, 2, out)
        self.assertIn("no verdict", out)

    def test_refuses_without_the_step_or_with_a_ref(self):
        with redirect_stderr(io.StringIO()):
            self.assertEqual(fvb.main(["--base", BASE]), 2)
            self.assertEqual(fvb.main(["--", "--ref", HEAD, "--step", "x"]), 2)
            self.assertEqual(fvb.main(["--"]), 2)

    def test_resolve_defaults_to_the_merge_base(self):
        calls = []

        def fake_git(*args):
            calls.append(args)
            return {"rev-parse": HEAD, "merge-base": BASE}[args[0]]

        with mock.patch.object(fvb, "git", side_effect=fake_git):
            self.assertEqual(fvb.resolve("", ""), (BASE, HEAD))
        self.assertEqual(calls[1], ("merge-base", HEAD, "origin/feat-cmux-next"))

    def test_resolve_explicit_base_run_both_and_judge_overlap(self):
        resolve_barrier = threading.Barrier(2, timeout=5)

        def fake_git(*args):
            resolve_barrier.wait()
            return HEAD if args[1] == "head-ref" else BASE

        with mock.patch.object(fvb, "git", side_effect=fake_git):
            self.assertEqual(fvb.resolve("head-ref", "base-ref"), (BASE, HEAD))

        wait_barrier = threading.Barrier(2, timeout=5)

        class BarrierProc:
            def __init__(self, code: int):
                self.code = code

            def wait(self):
                wait_barrier.wait()
                return self.code

        with tempfile.TemporaryDirectory() as out:
            done = fvb.run_both(
                {"base": ["cmd", "base"], "head": ["cmd", "head"]},
                Path(out),
                popen=lambda argv, stdout, stderr: BarrierProc(0 if argv[-1] == "base" else 1),
            )
        self.assertEqual(done["base"][0], 0)
        self.assertEqual(done["head"][0], 1)

        parse_barrier = threading.Barrier(2, timeout=5)
        orig_read = REDS.read

        def overlap_read(log: str):
            parse_barrier.wait()
            return orig_read(log)

        fake_reds = mock.Mock()
        fake_reds.read.side_effect = overlap_read
        fake_reds.classify.side_effect = REDS.classify
        code, lines = fvb.judge(fake_reds, swift_log([], ["ok"]), swift_log([], ["ok"]), 0, 0, "base")
        self.assertEqual(code, 0)
        self.assertTrue(lines[0].startswith("head green"))


if __name__ == "__main__":
    unittest.main()
