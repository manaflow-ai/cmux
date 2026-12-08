#!/usr/bin/env python3
"""Overflow memory floor: a job that needs 12 GiB or more never runs on the bare overflow label.

vars.CI_OVERFLOW_LINUX names one runner size for every job that reads it (a Namespace 4x8, 8 GB, on 2026-12-08;
a Blacksmith 4 vCPU, 16 GB, after). The acpmux cargo build's rustc peaks at 6.8 GB RSS and was SIGKILLed there
(run 48103587147, job 147609189408): the base red "agent pane acpmux cargo cache" for 3 h.
.github/job-size-classes.json holds each job's measured p95 memory (scripts/ci/runner_vocabulary.py measure).
A job measured at or over the floor must pick
`vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || vars.CI_OVERFLOW_LINUX || 'cmux-linux'` (or _XL), so the
overflow takes its size label.

Usage: overflow_memory_floor.py [--floor GIB]   exit 1, one line per offending job.
"""
import argparse
import json
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]


def offenders(floor):
    sizes = json.loads((ROOT / ".github/job-size-classes.json").read_text())["jobs"]
    out = []
    for f in sorted((ROOT / ".github/workflows").glob("*.yml")):
        try:
            doc = yaml.safe_load(f.read_text())
        except yaml.YAMLError:
            continue
        for jid, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            ro = str(job.get("runs-on", ""))
            if "CI_OVERFLOW_LINUX" not in ro or re.search(r"CI_OVERFLOW_LINUX_(L|XL)", ro):
                continue
            s = sizes.get(f".github/workflows/{f.name}|{job.get('name', jid)}")
            if s and s["mem_gib"] >= floor:
                out.append((f.name, jid, s["mem_gib"], s.get("oom", 0)))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--floor", type=float, default=12.0)
    bad = offenders(ap.parse_args().floor)
    for name, jid, mem, oom in bad:
        print(f"{name}: job {jid} measured {mem} GiB (oom {oom}) reads bare vars.CI_OVERFLOW_LINUX; add CI_OVERFLOW_LINUX_L")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
