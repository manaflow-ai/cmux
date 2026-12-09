#!/usr/bin/env python3
"""One runner vocabulary as sets: size classes from measured use, traits, and the carriers that serve them.

Leo, 2026-12-08: "ok but why are we so arbitrary with all these / do we have normalized labels etc that jobs expect or
at least have good sizing for each" (about an overflow that picked Namespace 4 CPU / 16 GB by hand), then "i mean you
know math / we can just have sets/unions/etc", and "if a computer has x amount of cpu y amount of ram then it can fit
a number of small jobs plus b medium jobs or c number of large jobs ... extremely simple math/estimtes of times then
we can keep packing as we go".

    runner_vocabulary.py measure DIR [--out .github/job-size-classes.json]
        each job's class from cmux-ci owned_elastic_runners' measured rows (oer-sizes/<host>.json, HQ's
        reconciler-state/now-census branch; each row is one run: memory.peak, mean and peak cores, disk, wall)
    runner_vocabulary.py table      the class table: limits, measured demand vectors, run time, carrier shapes
    runner_vocabulary.py pools      the runners.json class pools (overflow_linux_<class>), derived, never hand-picked

The data is .github/runner-vocabulary.json (classes, traits, carriers, routes) and .github/job-size-classes.json
(the measured class of each job). tests/test_ci_runner_vocabulary.py is the guard.
"""
from __future__ import annotations

import argparse
import glob
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VOCABULARY = ROOT / ".github" / "runner-vocabulary.json"
JOB_CLASSES = ROOT / ".github" / "job-size-classes.json"
REPO = "manaflow-ai/cmux"
MIN_RUNS = 3  # a job measured fewer times keeps its route: one run is not a size


def load(path: Path = VOCABULARY) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def sizes(vocab: dict) -> list[dict]:
    return sorted(vocab["sizes"], key=lambda s: (s["cores"], s["mem_gib"]))


def words(vocab: dict) -> set[str]:
    """Every word a runs-on may name."""
    return {*vocab["platforms"], *(s["word"] for s in vocab["sizes"]), *vocab["traits"]}


def size(vocab: dict, key: str) -> dict:
    return next(s for s in vocab["sizes"] if s["key"] == key)


def class_for(vocab: dict, cores: float, mem_gib: float, disk_gib: float = 0.0) -> str | None:
    """(pure) The smallest size whose limits hold the need, None when none does."""
    for s in sizes(vocab):
        if cores <= s["cores"] and mem_gib <= s["mem_gib"] and disk_gib <= s.get("disk_gib", math.inf):
            return s["key"]
    return None


def down_set(vocab: dict, cores: float, mem_gib: float) -> set[str]:
    """(pure) The size words a slot of CORES and MEM_GIB carries: every size it holds (an xl slot carries l, m, s)."""
    return {s["word"] for s in sizes(vocab) if s["cores"] <= cores and s["mem_gib"] <= mem_gib}


def shape_for(vocab: dict, carrier: str, key: str, traits: set[str] | frozenset = frozenset()) -> str | None:
    """(pure) The smallest shape of CARRIER whose set holds the job's set {size KEY} | TRAITS: cores and RAM at least
    the class's, and every trait the carrier has. None when the carrier has no such shape."""
    c = vocab["carriers"][carrier]
    if not set(traits) <= set(c.get("traits", ())):
        return None
    want = size(vocab, key)
    fit = [s for s in c.get("shapes", ()) if s["cores"] >= want["cores"] and s["mem_gib"] >= want["mem_gib"]]
    return min(fit, key=lambda s: (s["cores"] * s["mem_gib"], s["cores"]))["label"] if fit else None


def overflow_members(vocab: dict, key: str, route: str = "plain") -> list[str]:
    """(pure) The vendor members of a class's overflow pool, in the route's order (Blacksmith first, then Namespace,
    the second sponsor: scripts/ci/runner_pools.py NAMESPACE_LINUX), each the smallest shape holding the class."""
    out = []
    for carrier in vocab["routes"][route]:
        if carrier == "owned":
            continue
        label = shape_for(vocab, carrier, key, {"cmux-secret"} if route == "secret" else set())
        if label:
            out.append(label)
    return out


# runner_pools.MEMORY_FLOOR_REQUIRED_FROM: a pool led by this many vCPU or more declares min_vcpu.
MEMORY_FLOOR_FROM = 16


def pools(vocab: dict) -> dict[str, dict]:
    """(pure) The runners.json pools the overflow reads: overflow_linux_<key> per size. A class of 16 cores or more
    declares min_vcpu (its own cores), so the release valve never sends its jobs below the class."""
    out = {}
    for s in sizes(vocab):
        pool = {
            "why": f"Overflow for a {s['word']} job ({s['cores']} cores, {s['mem_gib']} GiB): the smallest vendor shape "
                   "holding it, Blacksmith first, then Namespace (the second sponsor); derived by "
                   "scripts/ci/runner_vocabulary.py pools from .github/runner-vocabulary.json, never hand-picked.",
            "ephemeral_only": True,
            "members": overflow_members(vocab, s["key"])}
        if s["cores"] >= MEMORY_FLOOR_FROM:
            pool["min_vcpu"] = s["cores"]
        out[f"overflow_linux_{s['key']}"] = pool
    return out


# -- measurement -------------------------------------------------------------------------------------------------------

def p95(values: list[float]) -> float:
    xs = sorted(v for v in values if v is not None)
    return xs[min(len(xs) - 1, max(0, math.ceil(0.95 * len(xs)) - 1))] if xs else 0.0


def p50(values: list[float]) -> float:
    xs = sorted(v for v in values if v is not None)
    return xs[len(xs) // 2] if xs else 0.0


def read_rows(folder: str) -> dict[str, list[dict]]:
    """{oer key: [row]} from every host's oer-sizes/<host>.json in FOLDER."""
    rows: dict[str, list[dict]] = defaultdict(list)
    for path in sorted(glob.glob(f"{folder}/*.json")):
        try:
            body = json.loads(Path(path).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        for key, runs in (body.get("sizes") or {}).items():
            rows[key] += [r for r in runs if isinstance(r, dict)]
    return rows


def need(vocab: dict, runs: list[dict]) -> dict:
    """(pure) A job's need from its runs, with the vocabulary's headroom, and its class."""
    h = vocab["headroom"]
    cores = max(1.0, p95([r.get("mean_cores") for r in runs]) * h["cores"])
    mem = max(1.0, p95([r.get("peak_mem") for r in runs]) / 2**30 * h["mem"])
    disk = p95([r.get("disk") for r in runs]) / 2**30 * h["disk"]
    return {"class": class_for(vocab, cores, mem, disk), "cores": round(cores, 2), "mem_gib": round(mem, 2),
            "disk_gib": round(disk, 2), "runs": len(runs), "wall_p50_s": round(p50([r.get("wall_s") for r in runs])),
            "minutes": round(sum(r.get("wall_s") or 0 for r in runs) / 60),
            "oom": sum(1 for r in runs if r.get("oom"))}


def measure(vocab: dict, rows: dict[str, list[dict]], repo: str = REPO) -> dict[str, dict]:
    """(pure) {"<workflow path>|<job name>": need} for REPO's jobs measured MIN_RUNS times or more. A row keyed by job
    name only (the table's older form) joins the one workflow path that name has."""
    by_name: dict[str, set[str]] = defaultdict(set)
    for key in rows:
        parts = key.split("|")
        if len(parts) == 3 and parts[0] == repo:
            by_name[parts[2]].add(parts[1])
    merged: dict[str, list[dict]] = defaultdict(list)
    for key, runs in rows.items():
        parts = key.split("|")
        if parts[0] != repo:
            continue
        if len(parts) == 3:
            merged[f"{parts[1]}|{parts[2]}"] += runs
        elif len(parts) == 2 and len(by_name.get(parts[1], ())) == 1:
            merged[f"{next(iter(by_name[parts[1]]))}|{parts[1]}"] += runs
    return {k: need(vocab, v) for k, v in sorted(merged.items()) if len(v) >= MIN_RUNS}


def demand_vectors(vocab: dict, jobs: dict[str, dict]) -> dict[str, dict]:
    """(pure) Per class: the p95 need of its jobs (what packing reserves), its p50 run time and job-minute share."""
    total = sum(j["minutes"] for j in jobs.values()) or 1
    out = {}
    for s in sizes(vocab):
        mine = [j for j in jobs.values() if j["class"] == s["key"]]
        out[s["key"]] = {"jobs": len(mine), "minutes_share": round(sum(j["minutes"] for j in mine) / total, 3),
                         "cores_p95": round(p95([j["cores"] for j in mine]), 1),
                         "mem_gib_p95": round(p95([j["mem_gib"] for j in mine]), 1),
                         "disk_gib_p95": round(p95([j["disk_gib"] for j in mine]), 1),
                         "wall_p50_s": round(p50([j["wall_p50_s"] for j in mine]))}
    return out


def table(vocab: dict, jobs: dict[str, dict]) -> str:
    d = demand_vectors(vocab, jobs)
    lines = ["| class | limit cores/GiB/disk | measured p95 cores/GiB/disk | run p50 | jobs | job-min | owned | "
             "Namespace | Blacksmith |", "|---|---|---|---|---|---|---|---|---|"]
    for s in sizes(vocab):
        v = d[s["key"]]
        lines.append(f"| {s['word']} | {s['cores']}/{s['mem_gib']}/{s.get('disk_gib', '-')} | {v['cores_p95']}/"
                     f"{v['mem_gib_p95']}/{v['disk_gib_p95']} | {v['wall_p50_s']} s | {v['jobs']} | "
                     f"{v['minutes_share']:.0%} | unit {s['cores']}c/{s['cores'] * 4}G, packs measured need | "
                     f"{shape_for(vocab, 'namespace', s['key']) or 'none'} | {shape_for(vocab, 'blacksmith', s['key'])} |")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("measure")
    m.add_argument("folder")
    m.add_argument("--out", default=str(JOB_CLASSES))
    sub.add_parser("table")
    sub.add_parser("pools")
    args = ap.parse_args(argv)
    vocab = load()
    if args.cmd == "measure":
        jobs = measure(vocab, read_rows(args.folder))
        body = {"$comment": "Measured by scripts/ci/runner_vocabulary.py measure from cmux-ci owned_elastic_runners rows "
                            "(oer-sizes/<host>.json on HQ's reconciler-state/now-census branch). Regenerate; never edit.",
                "demand": demand_vectors(vocab, jobs), "jobs": jobs}
        Path(args.out).write_text(json.dumps(body, indent=1, sort_keys=True) + "\n", encoding="utf-8")
        print(f"{len(jobs)} jobs measured -> {args.out}")
    elif args.cmd == "table":
        print(table(vocab, json.loads(JOB_CLASSES.read_text(encoding="utf-8"))["jobs"]))
    else:
        print(json.dumps(pools(vocab), indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
