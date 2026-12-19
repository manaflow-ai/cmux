#!/usr/bin/env python3
"""nightly timing: nightly.yml's job graph played forward with recorded durations and failures, many times.

Leo, 2026-12-11 ~02:10Z: "perhaps we ought to also have runner simulators that go faster-than-real time." and "i
really enjoy the idea of lots more things being faster-than-real times."

cmux scripts/nightly-sim/sim.py (cmux#79998, the NIGHTLY-canary checks) says which jobs of nightly.yml run, skip or
wait for a scenario, and why. It does not say how
long a nightly takes or how often it gets to its publish. This does, from the workflow file and history:

- the graph: every job of the workflow (its `needs`, its `if:` read for always()/failure()/!cancelled(), its display
  name, the steps it names), loaded with the vendored PyYAML nightly-sim reads it with (scripts/ci/_vendor);
- history (private, in cmux-infra): controller records grouped by workflow run. Each job keeps the lag from its
  last observed dependency's end to its own start, its duration and its outcome. For matching runner jobs,
  Release build phase marks split the Release step; the job retains the rest of its recorded duration.
- replay: draw one whole run per trial so signer waits, mutually exclusive paths and failures stay correlated.
  The candidate graph determines when each observed job can start. New steps use the median of past steps with
  the same name, and new jobs use a runner-class median. Measurements missing from history are named.

    timing.py history RECORDS.jsonl [--workflow WORKFLOW.yml] [--phase-log BUILD.log --phase-runner-prefix PREFIX]
    timing.py run [--workflow WORKFLOW.yml] [--trials 4000] [--target JOB ...]
    timing.py compare --base BASE.yml [--head HEAD.yml] [--phase-scale xcodebuild=0.8] [--summary FILE]
    timing.py run --lag-scale resolve-nightly-cmux-tui-client=0.5

`--lag-scale JOB=FACTOR` is an opt-in sensitivity experiment on the dependency-ready-to-start lag of
one workflow job ID. It keeps execution durations, sampled outcomes and dependency joins intact; the
lag includes more than runner queue time, and its reduction is hypothetical. Compare scales only head.

`check` (the guard, tests/test_nightly_timing.py) compares the checkout's nightly.yml with the accepted numbers in
nightly_timing_baseline.json and prints only relative changes (cmux is public); `check --write-baseline` accepts.
compare fails (exit 1) when the head's p90 wall to the target grows past max(10%, 120 s), or the share of trials
that reach the target green falls by more than 3 points. Python 3 standard library and sim.py's vendored YAML.
"""
from __future__ import annotations

import argparse
import json
import math
import random
import re
import statistics
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent  # scripts/ci (cmux-infra cmux/scripts/ci, laid over a cmux checkout)
sys.path.insert(0, str(HERE))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
REPO = HERE.parents[1]
HISTORY = HERE / "nightly_timing_history.json"
BASELINE = HERE / "nightly_timing_baseline.json"
WORKFLOW = REPO / ".github" / "workflows" / "nightly.yml"
TARGETS = ("nightly-next-one", "publish-nightly-next-github")  # the NIGHTLY's publish: one-job path, GitHub path
BUILD_RUN_MIN_JOBS = 8
SAMPLE_MAX = 200
P90_REL, P90_ABS_S, OK_DROP = 0.10, 120.0, 0.03
# Wald SPRT defaults for sequential early stopping in check/compare (Bonferroni-split across active gates).
SPRT_ALPHA = 0.01
SPRT_BETA = 0.01
SPRT_WALL_DELTA = 0.03
SPRT_OK_DELTA = 0.020
SPRT_MIN_TRIALS = 64
SPRT_MIN_GREEN = 32
SPRT_CHECK_EVERY = 16


def _kl_bernoulli(p: float, q: float) -> float:
    """Binary KL divergence D_KL(Bernoulli(p) || Bernoulli(q))."""
    eps = 1e-12
    p = min(max(p, eps), 1.0 - eps)
    q = min(max(q, eps), 1.0 - eps)
    return p * math.log(p / q) + (1.0 - p) * math.log((1.0 - p) / (1.0 - q))


def kl_balanced_pair(pc: float, side_p: float) -> tuple[float, float]:
    """Return (side_p, opp_p) straddling pc with D_KL(pc || opp_p) == D_KL(pc || side_p).

    Balancing the KL divergences places the LLR-neutral proportion p* exactly at pc, so for every
    sample size n >= 1 crossing the lower boundary B < 0 implies k/n is strictly on the pass side
    of pc and crossing the upper boundary A > 0 implies k/n is strictly on the fail side of pc.
    """
    eps = 1e-6
    pc = min(max(pc, 2 * eps), 1.0 - 2 * eps)
    side_p = min(max(side_p, eps), 1.0 - eps)
    target_kl = _kl_bernoulli(pc, side_p)
    if side_p < pc:
        lo, hi = pc, 1.0 - eps
        for _ in range(48):
            mid = 0.5 * (lo + hi)
            if _kl_bernoulli(pc, mid) < target_kl:
                lo = mid
            else:
                hi = mid
        return side_p, 0.5 * (lo + hi)
    lo, hi = eps, pc
    for _ in range(48):
        mid = 0.5 * (lo + hi)
        if _kl_bernoulli(pc, mid) < target_kl:
            hi = mid
        else:
            lo = mid
    return side_p, 0.5 * (lo + hi)


class BernoulliSPRT:
    """Wald Sequential Probability Ratio Test for Bernoulli(p0) (pass) vs Bernoulli(p1) (fail)."""

    def __init__(self, p0: float, p1: float, alpha: float, beta: float, min_samples: int = 1):
        if not (0.0 < p0 < 1.0 and 0.0 < p1 < 1.0 and p0 != p1):
            raise ValueError(f"invalid SPRT proportions: p0={p0}, p1={p1}")
        if not (0.0 < alpha < 0.5 and 0.0 < beta < 0.5):
            raise ValueError(f"invalid SPRT error bounds: alpha={alpha}, beta={beta}")
        self.p0 = p0
        self.p1 = p1
        self.alpha = alpha
        self.beta = beta
        self.min_samples = max(1, int(min_samples))
        self.upper = math.log((1.0 - beta) / alpha)
        self.lower = math.log(beta / (1.0 - alpha))
        self.llr_hit = math.log(p1 / p0)
        self.llr_miss = math.log((1.0 - p1) / (1.0 - p0))
        self.n = 0
        self.k = 0
        self.decision: str | None = None

    def llr(self) -> float:
        return self.k * self.llr_hit + (self.n - self.k) * self.llr_miss

    def observe(self, hit: bool) -> None:
        self.n += 1
        if hit:
            self.k += 1

    def check(self) -> str | None:
        if self.decision is None and self.n >= self.min_samples:
            val = self.llr()
            if val >= self.upper:
                self.decision = "fail"
            elif val <= self.lower:
                self.decision = "pass"
        return self.decision

    def expected_drift(self, p_true: float) -> float:
        return p_true * self.llr_hit + (1.0 - p_true) * self.llr_miss


class RegressionSPRT:
    """Joint Bonferroni-split Wald SPRT for nightly_timing regressions(b, h)."""

    def __init__(self, baseline: dict, alpha: float = SPRT_ALPHA, beta: float = SPRT_BETA,
                 wall_delta: float = SPRT_WALL_DELTA, ok_delta: float = SPRT_OK_DELTA):
        if not (0.0 < alpha < 0.5 and 0.0 < beta < 0.5):
            raise ValueError(f"invalid SPRT error bounds: alpha={alpha}, beta={beta}")
        self.alpha = alpha
        self.beta = beta
        self.wall_threshold: float | None = None
        wall_base = baseline.get("wall_p90_s")
        has_wall = isinstance(wall_base, (int, float)) and wall_base > 0
        ok_base = baseline.get("reach_ok")
        ok_bound = (ok_base - OK_DROP) if isinstance(ok_base, (int, float)) else None
        has_ok = ok_bound is not None and 0.005 < ok_bound < 0.995
        active = int(has_wall) + int(has_ok)
        self.wall_test: BernoulliSPRT | None = None
        self.ok_test: BernoulliSPRT | None = None
        if active == 0:
            return
        a_each = alpha / active
        b_each = beta / active
        if has_wall:
            self.wall_threshold = wall_base + max(P90_REL * wall_base, P90_ABS_S)
            p0_w, p1_w = kl_balanced_pair(0.10, max(1e-4, 0.10 - wall_delta))
            self.wall_test = BernoulliSPRT(p0_w, p1_w, a_each, b_each, min_samples=SPRT_MIN_GREEN)
        if has_ok:
            delta = min(ok_delta, ok_bound * 0.45, (1.0 - ok_bound) * 0.45)
            p0_ok, p1_ok = kl_balanced_pair(ok_bound, ok_bound + delta)
            self.ok_test = BernoulliSPRT(p0_ok, p1_ok, a_each, b_each, min_samples=SPRT_MIN_TRIALS)

    def active(self) -> bool:
        return self.wall_test is not None or self.ok_test is not None

    def observe(self, reached_ok: bool, wall_s: float | None) -> None:
        if self.ok_test is not None:
            self.ok_test.observe(reached_ok)
        if reached_ok and self.wall_test is not None and wall_s is not None and self.wall_threshold is not None:
            self.wall_test.observe(wall_s > self.wall_threshold)

    def resolved(self, n_done: int, oks: int) -> bool:
        if not self.active():
            return False
        ok_dec = self.ok_test.check() if self.ok_test is not None else "pass"
        wall_dec = self.wall_test.check() if self.wall_test is not None else "pass"
        if ok_dec == "fail" or wall_dec == "fail":
            return True
        return ok_dec == "pass" and wall_dec == "pass"

    def summary(self, n_done: int, max_trials: int) -> dict:
        decisions, llr = {}, {}
        bounds = None
        if self.wall_test is not None:
            self.wall_test.check()
            decisions["wall_p90"] = self.wall_test.decision or "truncated"
            llr["wall_p90"] = round(self.wall_test.llr(), 3)
            bounds = [round(self.wall_test.lower, 3), round(self.wall_test.upper, 3)]
        if self.ok_test is not None:
            self.ok_test.check()
            decisions["reach_ok"] = self.ok_test.decision or "truncated"
            llr["reach_ok"] = round(self.ok_test.llr(), 3)
            bounds = bounds or [round(self.ok_test.lower, 3), round(self.ok_test.upper, 3)]
        return {"stopped_early": n_done < max_trials, "trials": n_done, "max_trials": max_trials,
                "alpha": self.alpha, "beta": self.beta, "bounds": bounds,
                "decisions": decisions, "llr": llr}
RUNS_ON_FAILURE = re.compile(r"\b(always|failure|cancelled)\s*\(\s*\)")


def load_yaml(path: Path) -> dict:
    sys.path.insert(0, str(HERE / "_vendor"))
    import yaml  # noqa: PLC0415  the vendored PyYAML nightly-sim's sim.load_yaml reads the workflow with

    return yaml.load(path.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))


def _workflow_jobs():
    """tests/workflow_jobs.py, the one runs-on reader (it imports yaml: load_yaml puts the vendored one first)."""
    tests = str(HERE.parents[1] / "tests")
    if tests not in sys.path:
        sys.path.append(tests)
    import workflow_jobs  # noqa: PLC0415

    return workflow_jobs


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
    workflow_jobs = _workflow_jobs()
    out = {}
    for key, job in (wf.get("jobs") or {}).items():
        needs = job.get("needs") or []
        needs = [needs] if isinstance(needs, str) else list(needs)
        cond = str(job.get("if") or "")
        steps = [str(s.get("name") or s.get("id") or s.get("uses") or "") for s in job.get("steps") or []]
        out[key] = {"name": str(job.get("name") or key), "needs": needs,
                    "on_failure": bool(RUNS_ON_FAILURE.search(cond)), "class": runner_class(workflow_jobs.runs_on(job)),
                    "steps": steps, "uses": job.get("uses")}
    return out


def base_name(name: str) -> str:
    """A matrix leg's display name ("build (arm64)") is recorded per leg; its job's name may carry ${{ }}."""
    return re.sub(r"\s*\(.*\)$", "", gh_expressions.EXPRESSION.sub("", name)).strip()


PHASE_LINE = re.compile(r"nightly build phase: (.+?) took (\d+) s \(at (\d+) s\)")
RELEASE_STEP = "Build nightly app (Release)"


def record_start(row):
    if row.get("started_at"):
        start = row["started_at"]
        return _ts(start) if isinstance(start, str) else start
    return record_end(row) - (row.get("seconds") or 0)


def record_end(row):
    end = row.get("completed_at", row.get("at"))
    return _ts(end) if isinstance(end, str) else end


def phase_profiles(path):
    """Read contiguous phase marks from each marked Release step invocation."""
    profiles = []
    phases, elapsed = {}, 0
    for line in path.read_text().splitlines():
        mark = PHASE_LINE.search(line)
        if not mark:
            continue
        name, seconds, at = mark.groups()
        seconds, at = int(seconds), int(at)
        if name.startswith("setup ("):
            if elapsed and "xcodebuild" in phases:
                profiles.append(phases)
            phases, elapsed = {}, 0
        if at != elapsed + seconds:
            phases, elapsed = {}, 0
            continue
        name = re.sub(r" \(status \d+\)$", "", name)
        phases[name] = seconds
        elapsed = at
    if elapsed and "xcodebuild" in phases:
        profiles.append(phases)
    return profiles


def release_phases(row, profiles, runner_prefix, rng):
    if not profiles or row["job"] != "nightly-next-one" or not (row.get("runner_name") or "").startswith(runner_prefix):
        return {}
    release = next((step.get("s") for step in (row.get("steps") or []) if step.get("n") == RELEASE_STEP), None)
    if not release:
        return {}
    profile = rng.choice(profiles)
    scale = min(release, row["seconds"]) / sum(profile.values())
    return {name: round(seconds * scale, 2) for name, seconds in profile.items()}


def cmd_history(a) -> int:
    if a.phase_log and not a.phase_runner_prefix:
        raise SystemExit("--phase-log requires --phase-runner-prefix")
    workflow = graph(Path(a.workflow))
    names = {base_name(job["name"]): key for key, job in workflow.items()}
    profiles = phase_profiles(Path(a.phase_log)) if a.phase_log else []
    if a.phase_log and not profiles:
        raise SystemExit(f"no complete Release build phase profiles in {a.phase_log}")
    runs = defaultdict(list)
    with open(a.records) as f:
        for line in f:
            r = json.loads(line)
            if r.get("workflow_path") == ".github/workflows/nightly.yml":
                runs[r["run"]].append(r)
    built = [rows for rows in runs.values() if len(rows) >= BUILD_RUN_MIN_JOBS]
    rng = random.Random(7)
    phase_rng = random.Random(13)
    jobs, scenarios = {}, []
    real_wall = defaultdict(list)
    for rows in built:
        groups = defaultdict(list)
        for row in rows:
            name = base_name(row["job"])
            groups[names.get(name, name)].append(row)
        # The feed gives no workflow creation timestamp. Use the earliest observed
        # job's ready time, as the old comparator did.
        t0 = min(record_start(row) - (row.get("queue") or 0) for row in rows)
        starts, ends, selected = {}, {}, {}
        for key, legs in groups.items():
            attempt = max(row.get("attempt", 1) for row in legs)
            legs = [row for row in legs if row.get("attempt", 1) == attempt]
            starts[key] = min(record_start(row) for row in legs)
            ends[key] = max(record_end(row) for row in legs)
            selected[key] = next((row for row in legs if row["conclusion"] != "success"), legs[0])

        scenario = {}
        for key, row in selected.items():
            start, end = starts[key], ends[key]
            needs = workflow.get(key, {}).get("needs", [])
            # A dependency ending after the recorded start was absent from that
            # historical graph (or is from a later attempt).
            overlapping = [need for need in needs if need in ends and ends[need] > start]
            ready = max((ends[need] for need in needs if need in ends and need not in overlapping), default=t0)
            lag, duration = round(start - ready), round(end - start)
            succeeded = row["conclusion"] == "success"
            phases = release_phases(row, profiles, a.phase_runner_prefix, phase_rng)
            # Phases occupy part of the job, including when an older record has
            # step totals but only later logs have the phase split.
            scenario[key] = [lag, duration, succeeded, overlapping, phases]
            name = base_name(row["job"])
            if succeeded:
                real_wall[name].append(round(end - t0))
            d = jobs.setdefault(name, {"ran": 0, "fail": 0, "start_lag": [], "run": [],
                                       "failed_step": Counter(), "steps": defaultdict(list)})
            d["ran"] += 1
            d["fail"] += not succeeded
            d["start_lag"].append(lag)
            d["run"].append(duration)
            if row.get("failed_step"):
                d["failed_step"][row["failed_step"]] += 1
            for step in row.get("steps") or []:
                d["steps"][step.get("n", "")].append(int(step.get("s") or 0))
        scenarios.append({"jobs": scenario, "green_wall": {
            key: round(ends[key] - t0) for key, row in selected.items() if row["conclusion"] == "success"
        }})

    out = {"made": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "build_runs": len(built),
           "from": min((r["at"] for rows in built for r in rows), default=None),
           "until": max((r["at"] for rows in built for r in rows), default=None),
           "needs": {key: job["needs"] for key, job in workflow.items()},
           "phase_profiles": profiles, "jobs": {}, "scenarios": scenarios}
    for name, d in jobs.items():
        out["jobs"][name] = {"ran": d["ran"], "fail": d["fail"],
                             "start_lag": sorted(rng.sample(d["start_lag"], min(SAMPLE_MAX, len(d["start_lag"])))),
                             "run": sorted(rng.sample(d["run"], min(SAMPLE_MAX, len(d["run"])))),
                             "failed_step": dict(d["failed_step"].most_common(5)),
                             "steps": {k: int(statistics.median(v)) for k, v in d["steps"].items() if k},
                             "real_wall_p50": pct(real_wall[name], 50), "real_wall_p90": pct(real_wall[name], 90),
                             "real_ok": len(real_wall[name])}
    scenarios = out.pop("scenarios")
    metadata = json.dumps(out, sort_keys=True, indent=0)
    encoded_runs = ",\n".join(json.dumps(run, sort_keys=True, separators=(",", ":")) for run in scenarios)
    Path(a.out).write_text(metadata[:-2] + ',\n"scenarios": [\n' + encoded_runs + "\n]\n}\n")
    print(f"history: {len(built)} build runs, {len(jobs)} jobs, {len(profiles)} Release phase profiles -> {a.out}")
    return 0


def _ts(s: str) -> float:
    import datetime as dt
    return dt.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def simulate(g: dict, hist: dict, trials: int, targets, seed: int = 11, base: dict | None = None,
             phase_scale: dict | None = None, lag_scale: dict | None = None,
             sprt_baseline: dict | None = None, sprt_alpha: float = SPRT_ALPHA,
             sprt_beta: float = SPRT_BETA) -> dict:
    """BASE (the base graph, compare): a job history never saw that BASE has too never ran in BASE's runs, so it
    does not run here either; only a job new in this graph takes its runner class's median. A step new to a job
    against BASE adds the median history has for a step of that name."""
    H = hist["jobs"]
    scenarios = hist.get("scenarios") or []
    recorded_needs = hist.get("needs") or {}
    phase_scale = phase_scale or {}
    lag_scale = lag_scale or {}
    for key, factor in lag_scale.items():
        if key not in g:
            raise ValueError(f"unknown workflow job for lag scaling: {key}")
        if not 0 <= factor < float("inf"):
            raise ValueError(f"invalid lag scale for {key}: {factor}")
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
            lag = h.get("start_lag") or h.get("queue") or [0]
            plan[key] = {"p_run": min(1.0, h["ran"] / n_runs), "p_fail": h["fail"] / max(1, h["ran"]),
                         "lag": lag, "run": h["run"], "extra": extra}
        elif key in recorded_needs or not scenarios and (base is None or key in base):
            plan[key] = {"p_run": 0.0, "p_fail": 0.0, "lag": [0], "run": [0],
                         "extra": 0}  # never ran in history
        else:
            unmeasured.append(key)
            plan[key] = {"p_run": 1.0, "p_fail": 0.0, "lag": [5], "run": [default_run.get(j["class"], 60)],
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
    scenario_rng = random.Random(seed)
    sprt = RegressionSPRT(sprt_baseline, alpha=sprt_alpha, beta=sprt_beta) if sprt_baseline is not None else None
    if sprt is not None and not sprt.active():
        sprt = None
    walls, oks, crit = [], 0, Counter()
    n_done = 0
    for trial_idx in range(1, trials + 1):
        n_done = trial_idx
        observed = scenario_rng.choice(scenarios)["jobs"] if scenarios else None
        end, state, via = {}, {}, {}
        for k in order:
            needs = [n for n in g[k]["needs"] if n in g]
            p = plan[k]
            if observed is not None and k in recorded_needs:
                sample = observed.get(k)
                if sample is None:
                    state[k], end[k] = "skipped", 0.0
                    continue
                lag, duration, succeeded, overlaps, phases = sample
                new_needs = set(needs) - set(recorded_needs[k])
                needs = [n for n in needs if n not in overlaps and (n in observed or n in new_needs)]
                # Keep outcomes from the original workflow expressions (including
                # existing conditional needs) and apply new dependency failures.
                bad = any(state.get(n) != "success" and
                          (n in new_needs or n in observed and observed[n][2]) for n in needs)
                if bad and not g[k]["on_failure"]:
                    state[k], end[k] = "skipped", 0.0
                    continue
                duration += sum(seconds * (phase_scale.get(name, 1) - 1) for name, seconds in phases.items())
            else:
                start = max((end.get(n, 0.0) for n in needs), default=0.0)
                bad = any(state.get(n) != "success" for n in needs)
                if (bad and not g[k]["on_failure"]) or rng.random() >= p["p_run"]:
                    state[k], end[k] = "skipped", start
                    continue
                lag, duration = rng.choice(p["lag"]), rng.choice(p["run"])
                succeeded = rng.random() >= p["p_fail"]
            start = max((end.get(n, 0.0) for n in needs), default=0.0)
            via[k] = max(needs, key=lambda n: end.get(n, 0.0)) if needs else None
            # Only the observed dependency-to-start lag changes in a sensitivity trial.
            # Keep historical negative offsets unchanged, and never scale the job runtime.
            if lag >= 0:
                lag *= lag_scale.get(k, 1)
            end[k] = start + lag + max(0.0, duration + p["extra"])
            state[k] = "success" if succeeded else "failure"
        got = [k for k in tkeys if state.get(k) == "success"]
        wall_s = None
        if got:
            oks += 1
            t = max(got, key=lambda k: end[k])
            wall_s = end[t]
            walls.append(wall_s)
            k = t
            while k:
                crit[k] += 1
                k = via.get(k)
        if sprt is not None:
            sprt.observe(bool(got), wall_s)
            if trial_idx >= SPRT_MIN_TRIALS and trial_idx % SPRT_CHECK_EVERY == 0 and sprt.resolved(trial_idx, oks):
                break
    total = max(1, n_done)
    return {"trials": n_done, "targets": tkeys, "reach_ok": round(oks / total, 4),
            "wall_p50_s": pct(walls, 50), "wall_p90_s": pct(walls, 90),
            "critical_path": [k for k, c in crit.most_common() if c >= 0.5 * max(1, oks)],
            "unmeasured": unmeasured, "step_notes": step_notes,
            **({"lag_scale": lag_scale} if lag_scale else {}),
            **({"sprt": sprt.summary(n_done, trials)} if sprt is not None else {})}


def real_numbers(hist: dict, targets) -> dict:
    if hist.get("scenarios"):
        walls = []
        for scenario in hist["scenarios"]:
            green = [seconds for key, seconds in scenario["green_wall"].items() if key in targets]
            if green:
                walls.append(max(green))
        return {"wall_p50_s": pct(walls, 50), "wall_p90_s": pct(walls, 90),
                "reach_ok": round(len(walls) / len(hist["scenarios"]), 4)}
    rows = [h for n, h in hist["jobs"].items() if n in targets and h.get("real_ok")]
    if not rows:
        return {}
    h = max(rows, key=lambda h: h["real_ok"])
    return {"wall_p50_s": h["real_wall_p50"], "wall_p90_s": h["real_wall_p90"],
            "reach_ok": round(h["real_ok"] / max(1, hist["build_runs"]), 4)}


def cmd_run(a) -> int:
    hist = json.loads(Path(a.history).read_text())
    t0 = time.time()
    out = simulate(graph(Path(a.workflow)), hist, a.trials, a.target, phase_scale=dict(a.phase_scale),
                   lag_scale=dict(a.lag_scale))
    out["wall_s"] = round(time.time() - t0, 2)
    out["real"] = real_numbers(hist, out["targets"])
    print(json.dumps(out, indent=1))
    return 0


def cmd_compare(a) -> int:
    hist = json.loads(Path(a.history).read_text())
    gb = graph(Path(a.base))
    b = simulate(gb, hist, a.trials, a.target, base=gb)
    use_sprt = not getattr(a, "no_sprt", False)
    h = simulate(graph(Path(a.head)), hist, a.trials, a.target, base=gb, phase_scale=dict(a.phase_scale),
                 lag_scale=dict(a.lag_scale), sprt_baseline=b if use_sprt else None,
                 sprt_alpha=getattr(a, "sprt_alpha", SPRT_ALPHA), sprt_beta=getattr(a, "sprt_beta", SPRT_BETA))
    fails = regressions(b, h)
    new_unmeasured = sorted(set(h["unmeasured"]) - set(b["unmeasured"]))
    md = ["| nightly timing (recorded durations) | base | head |", "| --- | ---: | ---: |",
          f"| wall p50 s | {b['wall_p50_s']} | {h['wall_p50_s']} |",
          f"| wall p90 s | {b['wall_p90_s']} | {h['wall_p90_s']} |",
          f"| reaches target green | {b['reach_ok']:.1%} | {h['reach_ok']:.1%} |",
          f"| critical path | {' > '.join(reversed(b['critical_path']))} | {' > '.join(reversed(h['critical_path']))} |", ""]
    if a.lag_scale:
        md.append("Hypothetical dependency-ready-to-start lag factors (head only): " +
                  ", ".join(f"{key}={factor:g}" for key, factor in dict(a.lag_scale).items()))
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
    if a.write_baseline:
        h = simulate(g, hist, a.trials, a.target, base=g)
        if h["wall_p90_s"] is None:
            raise SystemExit("nightly timing: no trial reached the target green")
        Path(a.baseline).write_text(json.dumps({k: h[k] for k in ("wall_p50_s", "wall_p90_s", "reach_ok")}, indent=1) + "\n")
        print(f"nightly timing: baseline written to {a.baseline}")
        return 0
    b = json.loads(Path(a.baseline).read_text())
    use_sprt = not getattr(a, "no_sprt", False)
    h = simulate(g, hist, a.trials, a.target, base=g, sprt_baseline=b if use_sprt else None,
                 sprt_alpha=getattr(a, "sprt_alpha", SPRT_ALPHA), sprt_beta=getattr(a, "sprt_beta", SPRT_BETA))
    fails = regressions(b, h)
    if fails:
        print("nightly timing regressed: " + "; ".join(fails) + ". Details: python3 scripts/ci/nightly_timing.py run "
              "(cmux-infra); accept a deliberate change with `check --write-baseline` in cmux-infra.")
        return 1
    print(f"nightly timing: p90 wall {h['wall_p90_s'] / b['wall_p90_s'] - 1:+.0%}, reach green "
          f"{(h['reach_ok'] - b['reach_ok']) * 100:+.1f} points against the baseline (bound +10%/-3)")
    return 0


def parse_phase_scale(value):
    name, sep, factor = value.rpartition("=")
    try:
        number = float(factor)
    except ValueError:
        number = -1
    if not sep or not name or not 0 <= number < float("inf"):
        raise argparse.ArgumentTypeError("expected NAME=FACTOR with a nonnegative finite factor")
    return name, number


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    h = sub.add_parser("history")
    h.add_argument("records")
    h.add_argument("--workflow", default=str(WORKFLOW))
    h.add_argument("--phase-log", help="captured Release build phase lines")
    h.add_argument("--phase-runner-prefix", help="match history rows for the runner used to capture the phase log")
    h.add_argument("--out", default=str(HISTORY))
    for name in ("run", "compare"):
        p = sub.add_parser(name)
        p.add_argument("--history", default=str(HISTORY))
        p.add_argument("--phase-scale", type=parse_phase_scale, action="append", default=[], metavar="NAME=FACTOR")
        p.add_argument("--lag-scale", type=parse_phase_scale, action="append", default=[], metavar="JOB=FACTOR",
                       help="hypothetical dependency-ready-to-start lag factor for a workflow job ID")
        p.add_argument("--trials", type=int, default=4000)
        p.add_argument("--target", nargs="*", default=list(TARGETS))
        if name == "run":
            p.add_argument("--workflow", default=str(WORKFLOW))
        else:
            p.add_argument("--base", required=True)
            p.add_argument("--head", default=str(WORKFLOW))
            p.add_argument("--summary")
            p.add_argument("--no-sprt", action="store_true", help="disable Wald SPRT early stopping")
            p.add_argument("--sprt-alpha", type=float, default=SPRT_ALPHA)
            p.add_argument("--sprt-beta", type=float, default=SPRT_BETA)
    c = sub.add_parser("check")
    c.add_argument("--history", default=str(HISTORY))
    c.add_argument("--baseline", default=str(BASELINE))
    c.add_argument("--workflow", default=str(WORKFLOW))
    c.add_argument("--trials", type=int, default=4000)
    c.add_argument("--target", nargs="*", default=list(TARGETS))
    c.add_argument("--write-baseline", action="store_true")
    c.add_argument("--no-sprt", action="store_true", help="disable Wald SPRT early stopping")
    c.add_argument("--sprt-alpha", type=float, default=SPRT_ALPHA)
    c.add_argument("--sprt-beta", type=float, default=SPRT_BETA)
    a = ap.parse_args(argv)
    return {"history": cmd_history, "run": cmd_run, "compare": cmd_compare, "check": cmd_check}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
