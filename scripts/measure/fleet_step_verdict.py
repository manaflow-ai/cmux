#!/usr/bin/env python3
"""Whether a failed fleet step failed because its worker went away, not because the product failed.

usage: fleet_step_verdict.py STEP_LOG...

The cmux-ci client exits 1 for every failed step, whatever its cause. A step whose worker stopped renewing its lease
("lease lost: ..."), was lost ("worker lost") or could not clean its workspace failed on the machine, not on the
commit: no product result. Chat move Nightly readback run 48796016727 (2026-12-11) called such a step "a product
step failed", and the lost worker counted as a product base red.

Prints one line naming the worker, the step and the cause, and exits 0, when a log holds such a failure; prints
nothing and exits 1 when none does (a product failure, or no log). Standard library only, python3 -I.
"""
import re
import sys
from pathlib import Path

# The client's line for a step the controller failed: `cmux-ci: step <24 hex> failed on <worker>: <error>`.
FAILED = re.compile(r"^cmux-ci: step (?P<step>[0-9a-f]{24}) failed on (?P<host>[^\s:]+): (?P<cause>.+?)\s*$", re.M)
# The controller's errors for a worker that went away or could not run the step at all (no product verdict).
HOST_CAUSE = re.compile(r"^(?:lease lost\b|worker lost\b|worker went away\b|step workspace cleanup failed\b)")


def host_fault(text: str):
    """{"step", "host", "cause"} for the first host fault in TEXT (a client log), else None."""
    for m in FAILED.finditer(text or ""):
        if HOST_CAUSE.match(m.group("cause")):
            return {"step": m.group("step"), "host": m.group("host"), "cause": m.group("cause")}
    return None


def describe(fault: dict) -> str:
    return f"worker {fault['host']} lost step {fault['step']} ({fault['cause']}); this is no verdict on the commit"


def main(argv: list) -> int:
    for path in argv:
        try:
            text = Path(path).read_text(errors="replace")
        except OSError:
            continue
        fault = host_fault(text)
        if fault:
            print(describe(fault))
            return 0
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
