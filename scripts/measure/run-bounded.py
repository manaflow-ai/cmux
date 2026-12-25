#!/usr/bin/env python3
"""run-bounded.py SECONDS CMD...: runs CMD in its own process group and kills the group if it outlives SECONDS (exit 124)."""
import os, signal, subprocess, sys

limit = float(sys.argv[1])
proc = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    sys.exit(proc.wait(timeout=limit))
except subprocess.TimeoutExpired:
    print(f"run-bounded: {' '.join(sys.argv[2:3])} ran past {limit:.0f} s; stopping it", file=sys.stderr, flush=True)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            break
        try:
            proc.wait(timeout=10)
            break
        except subprocess.TimeoutExpired:
            pass
    sys.exit(124)
