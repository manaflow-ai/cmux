#!/usr/bin/env python3
"""Runs the CmuxMobileKit simulator tests that failed once more, one at a time with no other test beside them.

The kit's ~6,400 tests share one process, one main thread and the app's shared objects (the minute clock, the keyboard
notifications, the kept Chief). Two running together can fail each other, a different pair each run: one commit
failed 13 tests, then 6, then (capped at the cores) 9 others (cmux#87936, runs 51192632146 and 51243445725). A test the
change broke fails alone too. So a failure that also fails alone is the verdict, and one that passes alone is named in
a warning and does not fail the step.

  kit_recheck_alone.py --result OUT [--summary PATH] [--timeout S] --failed CODE BUNDLE [--measured CODE BUNDLE] \\
      -- xcodebuild test-without-building ARGS...

--failed is the main run (its exit code and result bundle), --measured the measured-alone pass
(scripts/ci/ios_kit_measured_alone.py), run again with its variable. A run whose code is 0 is left alone. Exits 0 only
when every failed test ran again and passed. Never excused, exit 1: a run that ended for another reason than a failed
test (a build error, a time out), no readable bundle, a test that crashed or never finished, a measured test that did
not run, and more than MOST failures (a broken change, not neighbours).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_kit_measured_alone as measured_alone  # noqa: E402

MOST = 25
WIDTH = {"TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH": "1"}
# xcodebuild's "tests failed", and the measured helper's own code for it.
TESTS_FAILED = {1, 65}
CRASH = re.compile(r"\bcrash|\bsignal\b|unexpected(ly)? exit|fatal error|restarting after", re.I)
DONE = {"Passed", "Failed", "Skipped", "Expected Failure"}


def cases(tree: dict | None) -> list[tuple[str, str, list[str]]]:
    """(TARGET/SUITE/test id, result, failure messages) for each test case of an xcresulttool test tree."""
    found: list[tuple[str, str, list[str]]] = []

    def messages(node: dict) -> list[str]:
        out = [node.get("name", "")] if node.get("nodeType") == "Failure Message" else []
        for child in node.get("children") or []:
            out += messages(child)
        return out

    def walk(node: dict, target: str) -> None:
        if node.get("nodeType") in ("Unit test bundle", "UI test bundle"):
            target = node.get("name", "")
        if node.get("nodeType") == "Test Case":
            ident = node.get("nodeIdentifier") or node.get("name", "")
            found.append((f"{target}/{ident}", node.get("result", ""), messages(node)))
            return
        for child in node.get("children") or []:
            walk(child, target)

    for root in (tree or {}).get("testNodes") or []:
        walk(root, "")
    return found


def read(bundle: str) -> dict | None:
    got = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", bundle, "--compact"],
                         capture_output=True, text=True, check=False)
    try:
        return json.loads(got.stdout) if got.returncode == 0 else None
    except ValueError:
        return None


def to_recheck(code: int, tree: dict | None, expected: list[str]) -> tuple[list[str], str]:
    """(failed ids to run alone, why the run cannot be excused or "")."""
    if code not in TESTS_FAILED:
        return [], f"it exited {code}, not for a failed test"
    if tree is None:
        return [], "its result bundle could not be read"
    all_cases = cases(tree)
    failed = sorted({ident for ident, result, _ in all_cases if result == "Failed"})
    if not failed:
        return [], "no failed test explains its exit code"
    for ident, result, texts in all_cases:
        if result not in DONE:
            return [], f"{ident} did not finish ({result or 'no result'})"
        if result == "Failed" and any(CRASH.search(t) for t in texts):
            return [], f"{ident} crashed"
    ran = {ident for ident, result, _ in all_cases if result != "Skipped"}
    missing = [t for t in expected if not any(measured_alone.under(r, t) for r in ran)]
    if missing:
        return [], f"{missing[0]} did not run"
    if len(failed) > MOST:
        return [], f"{len(failed)} tests failed, more than {MOST}"
    return failed, ""


def run_alone(command: list[str], ids: list[str], env: dict[str, str], result: str, timeout: float) -> tuple[int | None, dict | None]:
    """(xcodebuild's exit code, None when it was stopped; the bundle's test tree)."""
    shutil.rmtree(result, ignore_errors=True)
    proc = subprocess.Popen([*command, *(measured_alone.ONLY + i for i in ids), "-resultBundlePath", result],
                            env={**os.environ, **env}, start_new_session=True)
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.send_signal(signal.SIGINT)  # xcodebuild then closes the bundle
        try:
            proc.wait(timeout=60)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)  # its own session: xcodebuild and what it started
            proc.wait()
        return None, None
    return proc.returncode, read(result)


def main(argv: list[str]) -> int:
    if "--" not in argv:
        print("kit_recheck_alone.py: give the xcodebuild command after --", file=sys.stderr)
        return 2
    split = argv.index("--")
    parser = argparse.ArgumentParser(prog="kit_recheck_alone.py")
    parser.add_argument("--result", required=True)
    parser.add_argument("--summary")
    parser.add_argument("--timeout", type=float, default=600)
    parser.add_argument("--failed", nargs=2, metavar=("CODE", "BUNDLE"), required=True)
    parser.add_argument("--measured", nargs=2, metavar=("CODE", "BUNDLE"))
    args = parser.parse_args(argv[:split])
    command = argv[split + 1:]

    def say(line: str) -> None:
        print(line, flush=True)
        if args.summary:
            with open(args.summary, "a", encoding="utf-8") as out:
                out.write(line + "\n")

    runs = [("main run", args.failed, WIDTH, [])]
    if args.measured:
        expected = measured_alone.select(measured_alone.measured_ids(), ["-skip-testing:CmuxMobileInstantPerfTests"])
        runs.append(("measured-alone pass", args.measured, dict(measured_alone.ENV), expected))
    todo = []
    for name, (code, bundle), env, expected in runs:
        if int(code) == 0:
            continue
        ids, why = to_recheck(int(code), read(bundle), expected)
        if why:
            say(f"- kit recheck: the {name} stays red: {why}")
            return 1
        todo.append((name, ids, env))

    red = 0
    for number, (name, ids, env) in enumerate(todo):
        say(f"- kit recheck: {len(ids)} failed test(s) of the {name}, alone: {' '.join(ids)}")
        code, tree = run_alone(command, ids, env, f"{args.result}-{number}.xcresult", args.timeout)
        results = {ident: (result, texts) for ident, result, texts in cases(tree)}
        if code != 0 and all(results.get(ident, ("",))[0] == "Passed" for ident in ids):
            # Every test passed and the run still failed: a crash after the last one (teardown), never excused.
            red += 1
            say(f"- kit recheck: the {name} stays red: every test passed alone but the run exited {code}")
            continue
        for ident in ids:
            result, texts = results.get(ident, ("did not run", []))
            if result == "Passed":
                title = "kit test fails beside others" if name == "main run" else "kit test fails now and then alone"
                print(f"::warning title={title}::{ident} failed in the {name} and passed alone", flush=True)
                # The measured pass runs one test at a time: no neighbour to name, only a test that does not repeat.
                why = "passed alone, so its neighbours failed it" if name == "main run" else "passed on its second run alone"
                say(f"- kit recheck: {why}: {ident}")
            else:
                red += 1
                say(f"- kit recheck: STILL FAILS ALONE ({result}): {ident}")
                for text in texts:
                    say("    " + text)
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
