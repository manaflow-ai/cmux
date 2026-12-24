#!/usr/bin/env python3
"""cmux-next-ios/scripts/kit_recheck_alone.py excuses a failed kit test only when it passes alone.

A fake xcodebuild records its command and writes the bundle; a fake xcrun prints a bundle's test tree.

    python3 tests/test_ios_kit_recheck_alone.py
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios" / "scripts" / "kit_recheck_alone.py"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_kit_measured_alone as measured_alone  # noqa: E402

TARGET = "CmuxMobileLiveTests"
A, B = f"{TARGET}/OneTests/a()", f"{TARGET}/OneTests/b(running:)"
VARIABLE = "TEST_RUNNER_CMUX_KIT_MEASURED_ALONE"
WIDTH = "TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"


def tree(results: dict[str, str], message: str = "Expectation failed: x == y") -> dict:
    bundles: dict[str, list] = {}
    for ident, result in results.items():
        target, name = ident.split("/", 1)
        bundles.setdefault(target, []).append(
            {"nodeType": "Test Case", "name": name.rsplit("/", 1)[-1], "nodeIdentifier": name, "result": result,
             "children": [{"nodeType": "Failure Message", "name": message}] if result == "Failed" else []})
    return {"testNodes": [{"nodeType": "Test Plan", "name": "Kit", "children": [
        {"nodeType": "Unit test bundle", "name": target, "children": [
            {"nodeType": "Test Suite", "name": "Suite", "children": children}]}
        for target, children in bundles.items()]}]}


class RecheckTest(unittest.TestCase):
    def recheck(self, main: tuple[int, dict | None], alone: dict[str, str] | None = None,
                measured: tuple[int, dict | None] | None = None,
                alone_exit: int | None = None) -> tuple[int, str, list[dict]]:
        """(exit code, output, the xcodebuild calls); `alone`: each test's result when it runs again;
        `alone_exit`: that run's exit code, by default 0 when they all passed and 65 otherwise."""
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "bin").mkdir()
            (work / "alone.json").write_text(json.dumps(alone or {}))
            (work / "bin" / "xcodebuild").write_text(f"""#!{sys.executable}
import json, os, sys
sys.path.insert(0, {str(ROOT / 'tests')!r})
from test_ios_kit_recheck_alone import tree
args = sys.argv[1:]
with open({str(work / 'calls')!r}, 'a') as f:
    f.write(json.dumps({{'args': args, 'env': {{k: v for k, v in os.environ.items() if k.startswith('TEST_RUNNER_')}}}}) + '\\n')
alone = json.load(open({str(work / 'alone.json')!r}))
ids = [a.split(':', 1)[1] for a in args if a.startswith('-only-testing:')]
json.dump(tree({{i: alone[i] for i in ids if i in alone}}), open(args[args.index('-resultBundlePath') + 1], 'w'))
sys.exit({alone_exit!r} if {alone_exit!r} is not None else 0 if all(alone.get(i) == 'Passed' for i in ids) else 65)
""")
            (work / "bin" / "xcrun").write_text('#!/bin/sh\nwhile [ "$1" != "--path" ]; do shift; done\ncat "$2"\n')
            for tool in ("xcodebuild", "xcrun"):
                (work / "bin" / tool).chmod(0o755)
            args = ["--result", str(work / "again")]
            for flag, run in (("--failed", main), ("--measured", measured)):
                if run is None:
                    continue
                bundle = work / flag.strip("-")
                if run[1] is not None:
                    bundle.write_text(json.dumps(run[1]))
                args += [flag, str(run[0]), str(bundle)]
            done = subprocess.run([sys.executable, "-I", str(SCRIPT), *args, "--", "xcodebuild", "test-without-building"],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL,
                                  env=dict(os.environ, PATH=f"{work / 'bin'}{os.pathsep}{os.environ['PATH']}"))
            calls = work / "calls"
            seen = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
            return done.returncode, done.stdout + done.stderr, seen

    def test_failures_that_pass_alone_are_excused_and_named(self) -> None:
        code, out, calls = self.recheck((65, tree({A: "Failed", B: "Failed", f"{TARGET}/OneTests/c()": "Passed"})),
                                        {A: "Passed", B: "Passed"})
        self.assertEqual(code, 0, out)
        self.assertIn(f"::warning title=kit test fails beside others::{A} ", out)
        self.assertEqual([a for a in calls[0]["args"] if a.startswith("-only")], [f"-only-testing:{A}", f"-only-testing:{B}"])
        self.assertEqual(calls[0]["env"][WIDTH], "1")
        self.assertNotIn(VARIABLE, calls[0]["env"])

    def test_one_that_fails_alone_stays_red(self) -> None:
        code, out, _ = self.recheck((65, tree({A: "Failed", B: "Failed"})), {A: "Passed", B: "Failed"})
        self.assertEqual(code, 1, out)
        self.assertIn(f"STILL FAILS ALONE (Failed): {B}", out)

    def test_one_that_does_not_run_again_stays_red(self) -> None:
        for alone in ({}, {A: "Skipped"}):
            code, out, _ = self.recheck((65, tree({A: "Failed"})), alone)
            self.assertEqual(code, 1, out)

    def test_a_run_alone_that_crashes_after_its_tests_pass_stays_red(self) -> None:
        code, out, calls = self.recheck((65, tree({A: "Failed"})), {A: "Passed"}, alone_exit=74)
        self.assertEqual((code, len(calls)), (1, 1), out)
        self.assertIn("every test passed alone but the run exited 74", out)
        self.assertNotIn("::warning", out)

    def test_never_excused(self) -> None:
        many = {f"{TARGET}/OneTests/t{i}()": "Failed" for i in range(26)}
        for name, run in {
            "a time out": (124, tree({A: "Failed"})),
            "no bundle": (65, None),
            "no failed test": (65, tree({A: "Passed"})),
            "a crash": (65, tree({A: "Failed"}, "Crash: xctest at Array.append")),
            "a restart": (65, tree({A: "Failed"}, "Restarting after unexpected exit, crash, or test timeout")),
            "not finished": (65, tree({A: "Failed", B: "unknown"})),
            "too many": (65, tree(many)),
        }.items():
            with self.subTest(name):
                code, out, calls = self.recheck(run, {A: "Passed", **{k: "Passed" for k in many}})
                self.assertEqual((code, calls), (1, []), out)
                self.assertIn("stays red", out)

    def test_the_measured_pass_runs_again_with_its_variable(self) -> None:
        ids = measured_alone.select(measured_alone.measured_ids(), ["-skip-testing:CmuxMobileInstantPerfTests"])
        results = {i: "Passed" for i in ids}
        failed = next(i for i in ids if "(" in i)
        code, out, calls = self.recheck((0, None), {failed: "Passed"}, (1, tree({**results, failed: "Failed"})))
        self.assertEqual(code, 0, out)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["env"][VARIABLE], "1")
        # It already ran alone: no neighbours to blame.
        self.assertIn(f"passed on its second run alone: {failed}", out)
        self.assertNotIn("neighbours", out)
        # One that never ran is not excused by the failed one passing.
        absent = next(i for i in ids if i != failed)
        code, out, calls = self.recheck((0, None), {failed: "Passed"},
                                        (1, tree({**results, failed: "Failed", absent: "Skipped"})))
        self.assertEqual((code, calls), (1, []), out)

    def test_the_step_runs_it_after_both_passes(self) -> None:
        run = tomllib.loads((ROOT / "ci" / "steps.toml").read_text())["step"]["ios-kit"]["run"]
        self.assertIn('--failed "$sim" "$bundle" --measured "$measured"', run)
        self.assertLess(run.index("ios_kit_measured_alone.py run"), run.index("kit_recheck_alone.py"))


if __name__ == "__main__":
    unittest.main()
