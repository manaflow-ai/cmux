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

A job in a reusable workflow (`uses: ./.github/workflows/X.yml`) is measured under its caller's name, "CALLER.yml|<caller
job name> / <job name>" (a matrix adds " (i/n)"): the largest of those is the job's measurement. Read under its own
name only, pr-pipeline.yml's linux job (measured as pr-router.yml's "pr pipeline / linux", 11.3 GiB p95, class l, 11
OOM kills in 138 runs) passed while it read the bare label, and its webviews typecheck (tsgolint alone peaks at
8.3 GB RSS on 4 cores) was SIGKILLed twice on a 4x8 (cmux#77190, jobs 147499068051 and 147687324002, 2026-12-08).

Usage: overflow_memory_floor.py   exit 1, one line per job that does not fit.
"""
import json
import re
import sys
from pathlib import Path

import yaml

ROOT_TESTS = Path(__file__).resolve().parents[2] / "tests"
if str(ROOT_TESTS) not in sys.path:
    sys.path.append(str(ROOT_TESTS))
import workflow_jobs  # noqa: E402  (the one runs-on reader)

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
    """The overflow tier a runs-on names: its size variable, or the class pool it reads while the switch is on.

    `vars.CI_OVERFLOW_LINUX && fromJSON(vars.RUNNER_POOLS || '{}').overflow_linux_l` names the L pool, not the bare
    4x8: the bare variable there is only the on-off switch (cmux-tui-spec.yml acpmux-sim, #78480).
    """
    if re.search(r"\.overflow_linux_xl\b|CI_OVERFLOW_LINUX_XL\b", runs_on):
        return "_XL"
    if re.search(r"\.overflow_linux_l\b|CI_OVERFLOW_LINUX_L\b", runs_on):
        return "_L"
    return "" if re.search(r"CI_OVERFLOW_LINUX\b", runs_on) else None


def measured(sizes, keys):
    """The largest measurement among KEYS, each also read with a matrix suffix " (i/n)"; None if none has one."""
    found = [v for k, v in sizes.items() for key in keys
             if k == key or re.fullmatch(re.escape(key) + r" \(\d+/\d+\)", k)]
    return max(found, key=lambda v: v["mem_gib"]) if found else None


def callers(root):
    """{callee file name: ["CALLER.yml|<caller job name>", ...]} for every local reusable-workflow call."""
    out = {}
    for f in sorted((root / ".github/workflows").glob("*.yml")):
        try:
            doc = yaml.load(f.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        except yaml.YAMLError:
            continue
        for jid, job in ((doc or {}).get("jobs") or {}).items():
            uses = str(job.get("uses", "")) if isinstance(job, dict) else ""
            if uses.startswith("./.github/workflows/"):
                out.setdefault(uses.rsplit("/", 1)[1], []).append(f".github/workflows/{f.name}|{job.get('name', jid)}")
    return out


def misfits(root=ROOT):
    sizes = json.loads((root / ".github/job-size-classes.json").read_text())["jobs"]
    vocab = json.loads((root / ".github/runner-vocabulary.json").read_text())
    headroom = vocab["headroom"]["mem"]
    cap = caps(vocab)
    called = callers(root)
    out = []
    for f in sorted((root / ".github/workflows").glob("*.yml")):
        try:
            doc = yaml.load(f.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        except yaml.YAMLError:
            continue
        for jid, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            tier = tier_of(workflow_jobs.runs_on(job))
            if tier is None:
                continue
            name = job.get("name", jid)
            s = measured(sizes, [f".github/workflows/{f.name}|{name}"] + [f"{c} / {name}" for c in called.get(f.name, [])])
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
