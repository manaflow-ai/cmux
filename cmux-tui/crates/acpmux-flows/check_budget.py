#!/usr/bin/env python3
"""The acpmux flow contracts in the fast tier: build this crate's contract tests (tests/*.rs), run
every one, and fail when any test fails, when none ran, or when all of them together take the
budget (1 s) or longer. Leo, 2026-12-15: "let's also think ab how we can rapidly test regressions?
for things like those. like fast-path functions in milliseconds?"

The build is not timed (the fast tier's own cap bounds it); the run is: each test binary, started
and finished, back to back. A test that sleeps, waits on a network or spawns an app breaks the
budget here, which is the point: a flow's timeouts and retries run on the virtual clock
(src/harness.rs).

    python3 -I cmux-tui/crates/acpmux-flows/check_budget.py [--budget SECONDS]
"""
import argparse
import json
import re
import subprocess
import sys
import time
from pathlib import Path

CRATE = Path(__file__).resolve().parent
WORKSPACE = CRATE.parent.parent
PASSED = re.compile(r"test result: ok\. (\d+) passed")


def test_binaries():
    """The crate's test executables, built (`cargo test --no-run`)."""
    build = subprocess.run(
        ["cargo", "test", "--locked", "-p", "acpmux-flows", "--tests", "--no-run",
         "--message-format=json-render-diagnostics"],
        cwd=WORKSPACE, stdout=subprocess.PIPE, text=True, check=False)
    if build.returncode:
        sys.exit(f"FLOW-CONTRACTS build failed (exit {build.returncode})")
    found = []
    for line in build.stdout.splitlines():
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if message.get("reason") == "compiler-artifact" and message.get("executable") \
                and message.get("profile", {}).get("test"):
            found.append((message["target"]["name"], message["executable"]))
    return sorted(set(found))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--budget", type=float, default=1.0, help="seconds for every test together")
    args = parser.parse_args()
    binaries = test_binaries()
    total_tests, failed, total = 0, [], 0.0
    for name, path in binaries:
        start = time.monotonic()
        run = subprocess.run([path, "-q"], cwd=CRATE, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, check=False)
        seconds = time.monotonic() - start
        total += seconds
        passed = sum(int(n) for n in PASSED.findall(run.stdout))
        total_tests += passed
        print(f"FLOW-CONTRACTS {name}: {passed} passed in {seconds * 1000:.1f} ms")
        if run.returncode:
            failed.append(name)
            print(run.stdout)
    print(f"FLOW-CONTRACTS total: {total_tests} tests in {len(binaries)} binaries, "
          f"{total * 1000:.1f} ms (budget {args.budget * 1000:.0f} ms)")
    if failed:
        sys.exit(f"FLOW-CONTRACTS failed: {', '.join(failed)}")
    if total_tests == 0:
        sys.exit("FLOW-CONTRACTS ran no test: a renamed file must not leave the tier as a vacuous pass")
    if total >= args.budget:
        sys.exit(f"FLOW-CONTRACTS over budget: {total:.3f} s >= {args.budget:.3f} s; a contract "
                 "test sleeps or waits on something real: move its wait to the VirtualClock")
    return 0


if __name__ == "__main__":
    sys.exit(main())
