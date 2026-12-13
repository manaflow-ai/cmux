#!/usr/bin/env python3
"""nightly timing: nightly.yml's job graph played forward with recorded durations and failures, many times.

Leo, 2026-12-11 ~02:10Z: "perhaps we ought to also have runner simulators that go faster-than-real time." and "i
really enjoy the idea of lots more things being faster-than-real times."

cmux scripts/nightly-sim/sim.py (cmux#79998, the NIGHTLY-canary checks) says which jobs of nightly.yml run, skip or
wait for a scenario, and why. It does not say how
long a nightly takes or how often it gets to its publish. This does, from the workflow file and history:

- the graph: every job of the workflow (its `needs`, its `if:` read for always()/failure()/!cancelled(), its display
  name, the steps it names), loaded with the vendored PyYAML nightly-sim reads it with (scripts/ci/_vendor);
- history (`nightly_timing_history.json`, private: it stays in cmux-infra; written by `timing.py history RECORDS.jsonl`): per job display name, from the build
  controller's timing records of nightly.yml runs that built (a run with 8 or more jobs): how often it ran, its queue
  and run seconds (a bounded sample), how often it failed and in which step, and each step's seconds;
- the trial: a job starts when its needs end (plus a sampled queue), runs a sampled duration and fails at its
  recorded rate; a failed or skipped need skips it unless its `if:` runs on failure. A job history never saw takes
  the median job of its runner class and is named "unmeasured". A step the file adds to a job, if history knows a step
  of that name, adds its median; one history does not know is named.

    timing.py history RECORDS.jsonl [--out history.json]
    timing.py run [--workflow .github/workflows/nightly.yml] [--trials 4000] [--target JOB ...]
    timing.py compare --base BASE_nightly.yml [--head .github/workflows/nightly.yml] [--summary FILE]

`check` (the guard, tests/test_nightly_timing.py) compares the checkout's nightly.yml with the accepted numbers in
nightly_timing_baseline.json and prints only relative changes (cmux is public); `check --write-baseline` accepts.
compare fails (exit 1) when the head's p90 wall to the target grows past max(10%, 120 s), or the share of trials
that reach the target green falls by more than 3 points. Python 3 standard library and sim.py's vendored YAML.
"""
from __future__ import annotations

import argparse
import json
import random
import re
import statistics
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent  # scripts/ci (cmux-infra cmux/scripts/ci, laid over a cmux checkout)
REPO = HERE.parents[1]
HISTORY = HERE / "nightly_timing_history.json"
BASELINE = HERE / "nightly_timing_baseline.json"
WORKFLOW = REPO / ".github" / "workflows" / "nightly.yml"
TARGETS = ("nightly-next-one", "publish-nightly-next-github")  # the NIGHTLY's publish: one-job path, GitHub path
BUILD_RUN_MIN_JOBS = 8
SAMPLE_MAX = 200
P90_REL, P90_ABS_S, OK_DROP = 0.10, 120.0, 0.03
RUNS_ON_FAILURE = re.compile(r"\b(always|failure|cancelled)\s*\(\s*\)")


def load_yaml(path: Path) -> dict:
    sys.path.insert(0, str(HERE / "_vendor"))
    import yaml  # noqa: PLC0415  the vendored PyYAML nightly-sim's sim.load_yaml reads the workflow with

    return yaml.safe_load(path.read_text())


def pct(xs, p):
    if not xs:
        return None
    s = sorted(xs)
    return s[min(len(s) - 1, int(p / 100.0 * len(s)))]


def runner_class(runs_on) -> str:
    text = json.dumps(runs_on) if not isinstance(runs_on, str) else runs_on
    if "mac" in text or "glaeda" in text:
        return "mac"
    if "ubuntu" in text or "linux" in text:
        return "linux"
    return "other"


def graph(path: Path) -> dict:
    wf = load_yaml(path)
    out = {}
    for key, job in (wf.get("jobs") or {}).items():
        needs = job.get("needs") or []
        needs = [needs] if isinstance(needs, str) else list(needs)
        cond = str(job.get("if") or "")
        steps = [str(s.get("name") or s.get("id") or s.get("uses") or "") for s in job.get("steps") or []]
        out[key] = {"name": str(job.get("name") or key), "needs": needs,
                    "on_failure": bool(RUNS_ON_FAILURE.search(cond)), "class": runner_class(job.get("runs-on")),
                    "steps": steps, "uses": job.get("uses")}
    return out


def base_name(name: str) -> str:
    """A matrix leg's display name ("build (arm64)") is recorded per leg; its job's name may carry ${{ }}."""
    return re.sub(r"\s*\(.*\)$", "", re.sub(r"\$\{\{.*?\}\}", "", name)).strip()


def cmd_history(a) -> int:
    runs = defaultdict(list)
    with open(a.records) as f:
        for line in f:
            r = json.loads(line)
            if r.get("workflow_path") == ".github/workflows/nightly.yml":
                runs[r["run"]].append(r)
    built = {k: v for k, v in runs.items() if len(v) >= BUILD_RUN_MIN_JOBS}
    rng = random.Random(7)
    jobs: dict = {}
    for rows in built.values():
        seen = set()
        for r in rows:
            n = base_name(r["job"])
            if n in seen:
                continue  # one leg a run: a matrix's legs run side by side
            seen.add(n)
            d = jobs.setdefault(n, {"ran": 0, "fail": 0, "queue": [], "run": [], "failed_step": Counter(),
                                    "steps": defaultdict(list)})
            d["ran"] += 1
            d["fail"] += r.get("conclusion") == "failure"
            d["queue"].append(int(r.get("queue") or 0))
            d["run"].append(int(r.get("seconds") or 0))
            if r.get("failed_step"):
                d["failed_step"][r["failed_step"]] += 1
            for s in r.get("steps") or []:
                d["steps"][s.get("n", "")].append(int(s.get("s") or 0))
    out = {"made": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "build_runs": len(built),
           "from": min((r["at"] for v in built.values() for r in v), default=None),
           "until": max((r["at"] for v in built.values() for r in v), default=None), "jobs": {}}
    real_wall = defaultdict(list)
    for rows in built.values():
        t0 = min(_ts(r["at"]) - (r.get("seconds") or 0) - (r.get("queue") or 0) for r in rows)
        for r in rows:
            if r.get("conclusion") == "success":
                real_wall[base_name(r["job"])].append(int(_ts(r["at"]) - t0))
    for n, d in jobs.items():
        out["jobs"][n] = {"ran": d["ran"], "fail": d["fail"],
                          "queue": sorted(rng.sample(d["queue"], min(SAMPLE_MAX, len(d["queue"])))),
                          "run": sorted(rng.sample(d["run"], min(SAMPLE_MAX, len(d["run"])))),
                          "failed_step": dict(d["failed_step"].most_common(5)),
                          "steps": {k: int(statistics.median(v)) for k, v in d["steps"].items() if k},
                          "real_wall_p50": pct(real_wall.get(n), 50), "real_wall_p90": pct(real_wall.get(n), 90),
                          "real_ok": len(real_wall.get(n) or [])}
    Path(a.out).write_text(json.dumps(out, indent=0, sort_keys=True) + "\n")
    print(f"history: {len(built)} build runs, {len(jobs)} jobs -> {a.out}")
    return 0


def _ts(s: str) -> float:
    import datetime as dt
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def simulate(g: dict, hist: dict, trials: int, targets, seed: int = 11, base: dict | None = None) -> dict:
    """BASE (the base graph, compare): a job history never saw that BASE has too never ran in BASE's runs, so it
    does not run here either; only a job new in this graph takes its runner class's median. A step new to a job
    against BASE adds the median history has for a step of that name."""
    H = hist["jobs"]
    n_runs = max(1, hist.get("build_runs") or 1)
    by_class = defaultdict(list)
    for key, j in g.items():
        h = H.get(base_name(j["name"])) or H.get(key)
        if h and h["run"]:
            by_class[j["class"]].append(statistics.median(h["run"]))
    default_run = {c: statistics.median(v) for c, v in by_class.items()}
    plan, unmeasured, step_notes = {}, [], []
    for key, j in g.items():
        h = H.get(base_name(j["name"])) or H.get(key)
        if h and h["run"]:
            extra = 0
            before = Counter((base or {}).get(key, {}).get("steps") or []) if base and key in base else Counter(j["steps"])
            for s, c in (Counter(j["steps"]) - before).items():
                other = next((hh["steps"][s] for hh in H.values() if s in (hh.get("steps") or {})), None)
                if other is not None:
                    extra += other * c
                    step_notes.append(f"{key}: step '{s}' added, +{other} s (its recorded median)")
                else:
                    step_notes.append(f"{key}: step '{s}' added, no record of its duration (counted 0 s)")
            for s, c in (before - Counter(j["steps"])).items():
                other = (h.get("steps") or {}).get(s)
                if other is not None:
                    extra -= other * c
                    step_notes.append(f"{key}: step '{s}' removed, -{other} s")
            plan[key] = {"p_run": min(1.0, h["ran"] / n_runs), "p_fail": h["fail"] / max(1, h["ran"]),
                         "queue": h["queue"] or [0], "run": h["run"], "extra": extra}
        elif base is None or key in base:
            plan[key] = {"p_run": 0.0, "p_fail": 0.0, "queue": [0], "run": [0], "extra": 0}  # never ran in history
        else:
            unmeasured.append(key)
            plan[key] = {"p_run": 1.0, "p_fail": 0.0, "queue": [5], "run": [default_run.get(j["class"], 60)],
                         "extra": 0}
    order, seen = [], set()

    def visit(k, stack=()):
        if k in seen or k not in g:
            return
        for n in g[k]["needs"]:
            if n not in stack:
                visit(n, stack + (k,))
        seen.add(k)
        order.append(k)

    for k in g:
        visit(k)
    tkeys = [k for k in g if g[k]["name"] in targets or k in targets]
    rng = random.Random(seed)
    walls, oks, crit = [], 0, Counter()
    for _ in range(trials):
        end, state, via = {}, {}, {}
        for k in order:
            needs = [n for n in g[k]["needs"] if n in g]
            bad = [n for n in needs if state.get(n) != "success"]
            p = plan[k]
            if (bad and not g[k]["on_failure"]) or rng.random() >= p["p_run"]:
                state[k], end[k] = "skipped", max([end.get(n, 0.0) for n in needs] or [0.0])
                continue
            start = max([end.get(n, 0.0) for n in needs] or [0.0])
            via[k] = max(needs, key=lambda n: end.get(n, 0.0)) if needs else None
            end[k] = start + rng.choice(p["queue"]) + rng.choice(p["run"]) + p["extra"]
            state[k] = "failure" if rng.random() < p["p_fail"] else "success"
        got = [k for k in tkeys if state.get(k) == "success"]
        if got:
            oks += 1
            t = max(got, key=lambda k: end[k])
            walls.append(end[t])
            k = t
            while k:
                crit[k] += 1
                k = via.get(k)
    return {"trials": trials, "targets": tkeys, "reach_ok": round(oks / trials, 4),
            "wall_p50_s": pct(walls, 50), "wall_p90_s": pct(walls, 90),
            "critical_path": [k for k, c in crit.most_common() if c >= 0.5 * max(1, oks)],
            "unmeasured": unmeasured, "step_notes": step_notes}


def real_numbers(hist: dict, targets) -> dict:
    rows = [h for n, h in hist["jobs"].items() if n in targets and h.get("real_ok")]
    if not rows:
        return {}
    h = max(rows, key=lambda h: h["real_ok"])
    return {"wall_p50_s": h["real_wall_p50"], "wall_p90_s": h["real_wall_p90"],
            "reach_ok": round(h["real_ok"] / max(1, hist["build_runs"]), 4)}


def cmd_run(a) -> int:
    hist = json.loads(Path(a.history).read_text())
    t0 = time.time()
    out = simulate(graph(Path(a.workflow)), hist, a.trials, a.target)
    out["wall_s"] = round(time.time() - t0, 2)
    out["real"] = real_numbers(hist, a.target)
    print(json.dumps(out, indent=1))
    return 0


def cmd_compare(a) -> int:
    hist = json.loads(Path(a.history).read_text())
    gb = graph(Path(a.base))
    b = simulate(gb, hist, a.trials, a.target, base=gb)
    h = simulate(graph(Path(a.head)), hist, a.trials, a.target, base=gb)
    fails = regressions(b, h)
    new_unmeasured = sorted(set(h["unmeasured"]) - set(b["unmeasured"]))
    md = ["| nightly timing (recorded durations) | base | head |", "| --- | ---: | ---: |",
          f"| wall p50 s | {b['wall_p50_s']} | {h['wall_p50_s']} |",
          f"| wall p90 s | {b['wall_p90_s']} | {h['wall_p90_s']} |",
          f"| reaches target green | {b['reach_ok']:.1%} | {h['reach_ok']:.1%} |",
          f"| critical path | {' > '.join(reversed(b['critical_path']))} | {' > '.join(reversed(h['critical_path']))} |", ""]
    if new_unmeasured:
        md.append("New jobs with no history (median of their runner class): " + ", ".join(new_unmeasured))
    md += [f"- {n}" for n in h["step_notes"] if n not in b["step_notes"]]
    md.append("FAIL: " + "; ".join(fails) if fails else "PASS: no wall or success regression past the bound")
    text = "\n".join(md)
    print(text)
    if a.summary:
        with open(a.summary, "a") as f:
            f.write("## nightly timing\n\n" + text + "\n")
    return 1 if fails else 0


def regressions(b: dict, h: dict) -> list[str]:
    out = []
    if b.get("wall_p90_s") and h.get("wall_p90_s") and h["wall_p90_s"] > b["wall_p90_s"] + max(P90_REL * b["wall_p90_s"], P90_ABS_S):
        out.append(f"p90 wall to the NIGHTLY's publish +{h['wall_p90_s'] / b['wall_p90_s'] - 1:.0%}")
    if h["reach_ok"] < b["reach_ok"] - OK_DROP:
        out.append(f"share of runs that reach it green {(h['reach_ok'] - b['reach_ok']) * 100:+.1f} points")
    return out


def cmd_check(a) -> int:
    """The checkout's nightly.yml against the accepted numbers. Relative output only (cmux's logs are public)."""
    hist = json.loads(Path(a.history).read_text())
    g = graph(Path(a.workflow))
    h = simulate(g, hist, a.trials, a.target, base=g)
    if a.write_baseline:
        Path(a.baseline).write_text(json.dumps({k: h[k] for k in ("wall_p50_s", "wall_p90_s", "reach_ok")}, indent=1) + "\n")
        print(f"nightly timing: baseline written to {a.baseline}")
        return 0
    b = json.loads(Path(a.baseline).read_text())
    fails = regressions(b, h)
    if fails:
        print("nightly timing regressed: " + "; ".join(fails) + ". Details: python3 scripts/ci/nightly_timing.py run "
              "(cmux-infra); accept a deliberate change with `check --write-baseline` in cmux-infra.")
        return 1
    print(f"nightly timing: p90 wall {h['wall_p90_s'] / b['wall_p90_s'] - 1:+.0%}, reach green "
          f"{(h['reach_ok'] - b['reach_ok']) * 100:+.1f} points against the baseline (bound +10%/-3)")
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    h = sub.add_parser("history")
    h.add_argument("records")
    h.add_argument("--out", default=str(HISTORY))
    for name in ("run", "compare"):
        p = sub.add_parser(name)
        p.add_argument("--history", default=str(HISTORY))
        p.add_argument("--trials", type=int, default=4000)
        p.add_argument("--target", nargs="*", default=list(TARGETS))
        if name == "run":
            p.add_argument("--workflow", default=str(WORKFLOW))
        else:
            p.add_argument("--base", required=True)
            p.add_argument("--head", default=str(WORKFLOW))
            p.add_argument("--summary")
    c = sub.add_parser("check")
    c.add_argument("--history", default=str(HISTORY))
    c.add_argument("--baseline", default=str(BASELINE))
    c.add_argument("--workflow", default=str(WORKFLOW))
    c.add_argument("--trials", type=int, default=4000)
    c.add_argument("--target", nargs="*", default=list(TARGETS))
    c.add_argument("--write-baseline", action="store_true")
    a = ap.parse_args(argv)
    return {"history": cmd_history, "run": cmd_run, "compare": cmd_compare, "check": cmd_check}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
