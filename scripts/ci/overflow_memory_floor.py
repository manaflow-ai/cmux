#!/usr/bin/env python3
"""Overflow memory fit: a job's measured peak, with headroom, fits the smallest runner its overflow label can name.

vars.CI_OVERFLOW_LINUX names one runner shape for every job that reads it. On 2026-12-08 it named a Namespace 4x8
(8 GiB); the acpmux cargo build's rustc peaks at 6.8 GB RSS and was SIGKILLed there (run 48103587147, job
147609189408): the base red "agent pane acpmux cargo cache" for 3 h. The label a job reads decides the memory it can
land on, so this compares, per job:

    need = measured p95 mem_gib (.github/job-size-classes.json) x headroom.mem (.github/runner-vocabulary.json)
    cap  = the smallest mem_gib among the shapes the job's overflow variable can resolve to (OVERFLOW_SHAPES below,
           memory read from runner-vocabulary.json's carriers, never typed here)

A job that reads `vars.CI_OVERFLOW_LINUX_XL` is held to the XL shapes, `_L` to the L shapes, a bare
`vars.CI_OVERFLOW_LINUX` to the smallest shape the variable has named (the 4x8). need > cap fails. A job with no
measurement is skipped (a cmux-ci run records one).

Usage: overflow_memory_floor.py   exit 1, one line per job that does not fit.
"""
import json
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]

# The shapes each overflow variable can name: the Namespace and Blacksmith shapes the pool writer and the operators
# have set it to. A shape added here must exist in runner-vocabulary.json.
OVERFLOW_SHAPES = {
    "": ["nscloud-ubuntu-24.04-amd64-4x8", "blacksmith-4vcpu-ubuntu-2404"],
    "_L": ["nscloud-ubuntu-24.04-amd64-16x32", "blacksmith-16vcpu-ubuntu-2404"],
    "_XL": ["nscloud-ubuntu-24.04-amd64-32x64", "blacksmith-32vcpu-ubuntu-2404"],
}


def shape_memory(vocab):
    mem = {}
    for carrier in vocab["carriers"].values():
        for shape in carrier.get("shapes", []):
            mem[shape["label"]] = shape["mem_gib"]
    return mem


def caps(vocab):
    mem = shape_memory(vocab)
    return {tier: min(mem[label] for label in labels) for tier, labels in OVERFLOW_SHAPES.items()}


def tier_of(runs_on):
    if not re.search(r"CI_OVERFLOW_LINUX\b", runs_on):
        return None
    return "_XL" if "CI_OVERFLOW_LINUX_XL" in runs_on else "_L" if "CI_OVERFLOW_LINUX_L" in runs_on else ""


def misfits(root=ROOT):
    sizes = json.loads((root / ".github/job-size-classes.json").read_text())["jobs"]
    vocab = json.loads((root / ".github/runner-vocabulary.json").read_text())
    headroom = vocab["headroom"]["mem"]
    cap = caps(vocab)
    out = []
    for f in sorted((root / ".github/workflows").glob("*.yml")):
        try:
            doc = yaml.safe_load(f.read_text())
        except yaml.YAMLError:
            continue
        for jid, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            tier = tier_of(str(job.get("runs-on", "")))
            if tier is None:
                continue
            s = sizes.get(f".github/workflows/{f.name}|{job.get('name', jid)}")
            if not s:
                continue
            need = round(s["mem_gib"] * headroom, 1)
            if need > cap[tier]:
                out.append((f.name, jid, s["mem_gib"], need, tier, cap[tier], s.get("oom", 0)))
    return out


def main():
    bad = misfits()
    for name, jid, mem, need, tier, cap, oom in bad:
        label = "CI_OVERFLOW_LINUX" + tier
        nxt = "CI_OVERFLOW_LINUX_XL" if tier == "_L" or need > 32 else "CI_OVERFLOW_LINUX_L"
        print(f"{name}: job {jid} measured {mem} GiB (need {need} with headroom, oom {oom}) reads {label}, "
              f"whose smallest shape holds {cap} GiB; read {nxt} first")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
