#!/usr/bin/env python3
"""Run the exact-real scroll obligations with an installed Z3 CLI.

Fail closed on missing, additional, reordered, unknown, or wrong results.
No dependency download and no production code execution.
"""
import argparse
from pathlib import Path
import subprocess
import sys

EXPECTED = """interval-nonempty
unsat
interval-equivalence
unsat
reveal-feasible
unsat
reveal-minimal-unique
unsat
visible-stays-put
unsat
reveal-idempotent
unsat
reveal-nonexpansive
unsat
tla-reveal-equivalent
unsat
mutant-center-visible
sat
mutant-no-reveal
sat
anchor-shift-allowed
unsat
anchor-shift-maximal-unique
unsat
anchor-in-bounds-stays-in-bounds
unsat
anchor-full-shift-when-allowed
unsat
mutant-unbounded-anchor
sat"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--solver", default="z3", help="path to an installed Z3 CLI")
    args = parser.parse_args()
    model = Path(__file__).with_name("scroll-geometry.smt2")
    try:
        result = subprocess.run([args.solver, "-smt2", str(model)], capture_output=True,
                                text=True, timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        print(f"verification unavailable: {error}", file=sys.stderr)
        return 1
    print(result.stdout, end="")
    if result.stderr:
        print(result.stderr, end="", file=sys.stderr)
    if result.returncode != 0 or result.stderr or result.stdout.splitlines() != EXPECTED.splitlines():
        print("verification failed: expected the complete named result sequence", file=sys.stderr)
        return 1
    print("12 obligations verified; 3 negative controls detected")
    return 0


if __name__ == "__main__":
    sys.exit(main())
