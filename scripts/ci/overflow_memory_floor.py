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

_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_TIER_XL_RE = re.compile(r"\.overflow_linux_xl\b|CI_OVERFLOW_LINUX_XL\b")
_TIER_L_RE = re.compile(r"\.overflow_linux_l\b|CI_OVERFLOW_LINUX_L\b")
_TIER_BARE_RE = re.compile(r"CI_OVERFLOW_LINUX\b")
_MATRIX_SUFFIX_RE = re.compile(r" \(\d+/\d+\)\Z")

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
    if _TIER_XL_RE.search(runs_on):
        return "_XL"
    if _TIER_L_RE.search(runs_on):
        return "_L"
    return "" if _TIER_BARE_RE.search(runs_on) else None


def measured(sizes, keys):
    """The largest measurement among KEYS, each also read with a matrix suffix " (i/n)"; None if none has one."""
    key_set = set(keys)
    best = None
    for k, v in sizes.items():
        if k in key_set:
            matched = True
        else:
            m = _MATRIX_SUFFIX_RE.search(k)
            matched = bool(m and k[:m.start()] in key_set)
        if matched and (best is None or v["mem_gib"] > best["mem_gib"]):
            best = v
    return best


def _index_sizes(sizes):
    """Pre-index sizes by exact key and matrix-stripped base key, keeping largest mem_gib (first on tie)."""
    index = {}
    for order, (k, v) in enumerate(sizes.items()):
        mem = v["mem_gib"]
        m = _MATRIX_SUFFIX_RE.search(k)
        targets = (k, k[:m.start()]) if m else (k,)
        for target in targets:
            prev = index.get(target)
            if prev is None or mem > prev[0] or (mem == prev[0] and order < prev[1]):
                index[target] = (mem, order, v)
    return index


def _load_workflows(root, *, callers_only=False):
    """Parse workflow YAML files once, skipping files that cannot mention callers or overflow labels."""
    docs = []
    for f in sorted((root / ".github/workflows").glob("*.yml")):
        text = f.read_text(encoding="utf-8")
        if callers_only:
            if "./.github/workflows/" not in text and "\\" not in text:
                continue
        elif ("./.github/workflows/" not in text
              and "CI_OVERFLOW_LINUX" not in text
              and "overflow_linux_" not in text
              and "\\" not in text):
            continue
        try:
            doc = yaml.load(text, Loader=_YAML_LOADER)
        except yaml.YAMLError:
            continue
        docs.append((f.name, doc))
    return docs


def _callers_from_docs(docs):
    out = {}
    for fname, doc in docs:
        for jid, job in ((doc or {}).get("jobs") or {}).items():
            uses = str(job.get("uses", "")) if isinstance(job, dict) else ""
            if uses.startswith("./.github/workflows/"):
                out.setdefault(uses.rsplit("/", 1)[1], []).append(f".github/workflows/{fname}|{job.get('name', jid)}")
    return out


def callers(root):
    """{callee file name: ["CALLER.yml|<caller job name>", ...]} for every local reusable-workflow call."""
    return _callers_from_docs(_load_workflows(root, callers_only=True))


def misfits(root=ROOT):
    sizes = json.loads((root / ".github/job-size-classes.json").read_text())["jobs"]
    vocab = json.loads((root / ".github/runner-vocabulary.json").read_text())
    headroom = vocab["headroom"]["mem"]
    cap = caps(vocab)
    size_index = _index_sizes(sizes)
    docs = _load_workflows(root)
    called = _callers_from_docs(docs)
    out = []
    for fname, doc in docs:
        for jid, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            tier = tier_of(workflow_jobs.runs_on(job))
            if tier is None:
                continue
            name = job.get("name", jid)
            keys = [f".github/workflows/{fname}|{name}"] + [f"{c} / {name}" for c in called.get(fname, [])]
            best = None
            for key in keys:
                hit = size_index.get(key)
                if hit is not None and (best is None or hit[0] > best[0] or (hit[0] == best[0] and hit[1] < best[1])):
                    best = hit
            if best is None:
                continue
            s = best[2]
            need = round(s["mem_gib"] * headroom, 1)
            if need > cap[tier]:
                out.append((fname, jid, s["mem_gib"], need, tier, cap[tier], s.get("oom", 0)))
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
