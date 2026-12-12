#!/usr/bin/env python3
"""replay-under-load.sh --renders turns on the bench's RENDERS=1 counts: a fleet step's env allowlist refuses RENDERS,
so the flag is the only way a Mac run asks for them (2026-11-30). The arm exports it before the --cores re-exec, and the
log is printed whole when it is set."""
import pathlib, re, sys

src = (pathlib.Path(__file__).resolve().parents[1] / "replay-under-load.sh").read_text()
arm = re.search(r"^\s*--renders\)(.*)$", src, re.M)
if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if not arm or "export RENDERS=1" not in arm.group(1):
        sys.exit("replay-under-load.sh: no --renders arm exporting RENDERS=1")
    if src.index("--renders)") > src.index('exec taskset'):
        sys.exit("replay-under-load.sh: --renders is parsed after the --cores re-exec")
    if '"${RENDERS:-}" = 1' not in src:
        sys.exit("replay-under-load.sh: RENDERS=1 no longer prints the bench log")
    print("ok")
