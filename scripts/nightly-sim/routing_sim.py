#!/usr/bin/env python3
"""Routing and capacity replay: what a change to the workflows does to the runner queues, before it merges.

Leo, 2026-12-11: "perhaps we ought to also have runner simulators that go faster-than-real time." and
2026-12-12: "we need to guard and absolutely prevent situations like this from happening; the new simulators i had
introduced with chatgpt are meant to prevent things like that".

What it guards. A pull request changed one shared reusable workflow's `runs-on` to a narrow self-hosted label that
only a few runners carried. Every workflow calls that reusable workflow as its first job, so every push queued dozens
of jobs on that one label. The queue grew past a thousand runs while hundreds of runners with other labels sat idle.
The structural nightly simulator passed it: it walks the nightly job graph and never asks which runners can take a
job. This file asks that question.

How. For a base tree and a head tree it:
1. expands every workflow a pull request push starts (reusable workflows inlined, with their `with:` inputs) into
   the jobs it queues, and renders each job's `runs-on` with the nightly simulator's expression evaluator
   (scripts/nightly-sim/expr.py) under a same-repository pull request context and the given repository variables;
2. matches each job's label set to the runners in a census (GitHub's runner listing shape: name, status, busy,
   labels): a job can run on an online runner that carries every one of its labels. A label set no listed runner
   carries is elastic (a vendor or hosted pool) when it looks like one, else stranded;
3. replays pushes at a measured rate, faster than real time (hours of queue in well under a second), with each
   job holding a runner for its measured duration, and reports per label set the queue depth, the p95 and oldest
   wait and the backlog left at the end;
4. compares head with base and fails on: a stranded label set the head adds or feeds more, a new literal
   self-hosted label in a `runs-on` (labels belong in repository variables, so one variable change reroutes every
   open pull request), more jobs per push than the base past a bound, and a label set whose wait or backlog the
   head makes worse past a bound.

Inputs are files, so the same run reproduces anywhere: --census (runner listing JSON), --vars (repository variables
JSON: {"RUNNER_POOLS": "{...}", ...}), --durations (JSON {"workflow-file|job-id": seconds}). With no census the
structural checks (literal labels, fan-out) still run.

Usage:
  routing_sim.py compare --base BASE_TREE --head HEAD_TREE [--census FILE] [--vars FILE] [--durations FILE]
                         [--push-rate N] [--hours H] [--json]
  routing_sim.py run --tree TREE ...            one tree's replay
"""
from __future__ import annotations

import argparse
import fnmatch
import heapq
import json
import math
import os
import random
import re
import sys
from collections import defaultdict, deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

HERE = Path(__file__).resolve().parent


def _load_expr(expr_dir: str | None = None):
    """The nightly simulator's expression evaluator: --expr-dir, beside this file, or the tree's scripts/nightly-sim."""
    for d in [expr_dir, str(HERE), str(HERE.parent / "nightly-sim"), str(HERE.parents[1] / "scripts" / "nightly-sim")]:
        if d and (Path(d) / "expr.py").is_file():
            if d not in sys.path:
                sys.path.insert(0, d)
            import expr  # type: ignore  # noqa: E402
            return expr
    raise SystemExit("routing_sim: scripts/nightly-sim/expr.py not found (pass --expr-dir)")


try:
    import yaml  # type: ignore
except ImportError:  # pragma: no cover
    yaml = None

# Bounds of the gate. A head fails when it crosses one; each is a plain number so a reviewer can read it.
FANOUT_ABS = 10          # more jobs per push than the base by at least this many ...
FANOUT_REL = 0.05        # ... and by at least this fraction
WAIT_P95_ABS_S = 120     # a label set's p95 wait grows by more than this ...
WAIT_P95_FLOOR_S = 600   # ... and ends above this
BACKLOG_ABS = 25         # or the backlog left at the end grows by at least this many jobs
# SATURATED_BASE (2026-12-14): the replay prices every job of every workflow on every push (no `if:` or router skip;
# 300 s for each job --durations does not name) at 40 pushes an hour, so on that day's census the base tree alone asked
# cmux-linux for about 3.7x its 165 runners: feat-cmux-next replayed p95 31076 s with 23171 jobs left at the end while
# the live queue held 1 job. On a queue the base replay itself cannot drain, any head that adds a minute of work reads
# as a regression (cmux#78472: p95 30754 s -> 30777 s, backlog +125; cmux#78127: cmux-need-gate-control backlog
# 117 -> 146). There the replayed wait says nothing about the head; the head fails only when the work it adds is a real
# share of what that queue's runners serve between two pushes.
LOAD_SHARE = 0.10        # on a queue the base cannot drain: the head adds at least this share of its runners' time
ELASTIC_BOOT_S = 20.0    # a vendor runner's measured start (Blacksmith about 20 s, Namespace about 12 s)
DEFAULT_PUSH_RATE = 40.0  # pull request pushes an hour when none is measured
DEFAULT_HOURS = 4.0
DEFAULT_DURATION_S = 300.0
PATHS_WEIGHT = 0.35      # a workflow with a `paths:` filter starts on this share of pushes (same for base and head)
# Labels a listed runner never carries but a vendor or GitHub fleet serves on demand.
ELASTIC = re.compile(r"^(ubuntu-|windows-|macos-|blacksmith-|nscloud-|namespace-|depot-|warp-|buildjet-)", re.I)
# OWNED_JIT_ELASTIC (2026-12-13): owned_elastic_runners registers one JIT runner per queued job (HOST-el-<8 hex>) and
# deletes it after, so the census holds only the few alive at that second. Replayed as fixed servers, a label only JIT
# runners carry looked like one runner: cmux-need-secret-deploy read "1 online runner, p95 wait 25594 s" in NOW's
# routing-drift while its real jobs (image roll 49066811921, 04:29Z) started within a minute. A label set whose every
# listed carrier is a JIT runner scales on demand like a vendor pool, after the elastic tick and registration.
# LHR_JIT_ELASTIC (2026-12-14): lane-host-runners does the same on lane hosts'
# spare cores and RAM: one JIT runner per queued cmux-lane-host-linux job, named HOST-lhr-<8 hex>, started up to each
# host's fit. Replayed as a fixed pool of the 5 to 7 alive at census time, cmux#78472's land-judge replay (00:12Z)
# read cmux-lane-host-linux as "p95 wait 12449 s, oldest 13450 s, 222 jobs backlog" (base already 5265 s) while the
# live queue (ci-queue-why, 00:15Z) held 1 job, oldest 0 min, p90 wait 2 s. Every per-job JIT name is in this pattern.
OWNED_JIT = re.compile(r"-(?:el|lhr)-[0-9a-f]{8}$")
OWNED_JIT_START_S = 60.0  # owned_elastic_runners' 10 s tick plus a JIT registration and listener start
GENERIC = {"self-hosted", "linux", "x64", "arm64", "macos", "windows"}


@dataclass(frozen=True)
class Job:
    workflow: str
    job: str
    labels: tuple[str, ...]
    weight: float
    literal: tuple[str, ...] = ()   # literal labels written in the runs-on text
    error: str = ""


@dataclass
class TreeResult:
    jobs: list[Job]
    replay: dict[str, Any] = field(default_factory=dict)
    live: frozenset[str] = frozenset()  # the tree's .github/live-runner-labels.txt

    @property
    def per_push(self) -> float:
        return sum(j.weight for j in self.jobs)


# ---- workflows -----------------------------------------------------------------------------------------------------
def _read_yaml(path: Path) -> Any:
    if yaml is None:
        raise SystemExit("routing_sim: PyYAML is required")
    text = path.read_text(encoding="utf-8", errors="replace")
    # PyYAML reads a bare `on:` key as True; keep the workflow's own key.
    return yaml.load(text, Loader=_Loader)


if yaml is not None:
    _BASE_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)

    class _Loader(_BASE_SAFE_LOADER):
        pass
    # `on`, `yes`, `no` stay strings, as GitHub reads them.
    _Loader.yaml_implicit_resolvers = {
        k: [(tag, rx) for tag, rx in v if tag != "tag:yaml.org,2002:bool"]
        for k, v in _BASE_SAFE_LOADER.yaml_implicit_resolvers.items()
    }
else:  # pragma: no cover
    _Loader = None


def _triggers(doc: Mapping) -> dict:
    on = doc.get("on", doc.get(True))
    if isinstance(on, str):
        return {on: {}}
    if isinstance(on, list):
        return {k: {} for k in on}
    return dict(on or {})


def _pr_weight(doc: Mapping) -> float:
    """The share of same-repository pull request pushes this workflow starts on: 0 when it never does."""
    on = _triggers(doc)
    trig = on.get("pull_request") if "pull_request" in on else on.get("pull_request_target") \
        if "pull_request_target" in on else None
    if trig is None and "pull_request" not in on and "pull_request_target" not in on:
        return 0.0
    trig = trig or {}
    types = trig.get("types") if isinstance(trig, Mapping) else None
    if types and "synchronize" not in types:
        return 0.0
    if isinstance(trig, Mapping) and (trig.get("paths") or trig.get("paths-ignore")):
        return PATHS_WEIGHT
    return 1.0


_LITERAL = re.compile(r"'((?:[^']|'')*)'")
_FORK_COND_RE = re.compile(r"repository_owner\s*!=|head\.repo\.full_name\s*!=|head\.repo\.fork")
_CMP_LIT_RE = re.compile(r"(?:==|!=)\s*'((?:[^']|'')*)'|'((?:[^']|'')*)'\s*(?:==|!=)")
_STR_FN_ARGS_RE = re.compile(r"(?:startsWith|endsWith|contains)\(([^)]*)\)", re.I)
_DYNAMIC_IF_RE = re.compile(r"\b(?:needs|steps|jobs)\.")


def _literals(runs_on: Any) -> tuple[str, ...]:
    """The label literals a runs-on value writes, outside fork-only alternatives (the fork branch needs a literal)."""
    out: list[str] = []
    texts: list[str] = []
    if isinstance(runs_on, str):
        texts = [runs_on]
    elif isinstance(runs_on, list):
        texts = [str(x) for x in runs_on]
    elif isinstance(runs_on, Mapping):
        texts = [str(x) for x in ([runs_on.get("labels")] if isinstance(runs_on.get("labels"), str)
                                  else list(runs_on.get("labels") or []))]
    for t in texts:
        if "${{" not in t:
            out.append(t.strip())
            continue
        for expr_text in gh_expressions.EXPRESSION.findall(t):
            for alt in _split_or(expr_text):
                if _FORK_COND_RE.search(alt):
                    continue
                lits = _LITERAL.findall(alt)
                if not lits:
                    continue
                excluded: set[str] = set()
                if "==" in alt or "!=" in alt:
                    for a, b in _CMP_LIT_RE.findall(alt):
                        excluded.add((a or b).replace("''", "'"))
                if "(" in alt:
                    for args_txt in _STR_FN_ARGS_RE.findall(alt):
                        for fn_lit in _LITERAL.findall(args_txt):
                            excluded.add(fn_lit.replace("''", "'"))
                for raw_lit in lits:
                    lit = raw_lit.replace("''", "'")
                    if lit in excluded:
                        continue
                    if lit and not lit.startswith(("[", "{")):
                        out.append(lit)
    return tuple(dict.fromkeys(out))


def _split_or(text: str) -> list[str]:
    """Top-level `||` alternatives of an expression (quotes and parentheses respected)."""
    parts, depth, quoted, cur, i = [], 0, False, [], 0
    while i < len(text):
        c = text[i]
        if c == "'":
            quoted = not quoted
        elif not quoted and c == "(":
            depth += 1
        elif not quoted and c == ")":
            depth -= 1
        elif not quoted and depth == 0 and text.startswith("||", i):
            parts.append("".join(cur))
            cur, i = [], i + 2
            continue
        cur.append(c)
        i += 1
    parts.append("".join(cur))
    return parts


def _labels_of(value: Any) -> tuple[str, ...]:
    if value is None:
        return ()
    if isinstance(value, str):
        value = value.strip()
        if value.startswith("["):
            try:
                return tuple(str(v) for v in json.loads(value))
            except ValueError:
                pass
        return (value,) if value else ()
    if isinstance(value, (list, tuple)):
        return tuple(str(v) for v in value if str(v))
    if isinstance(value, Mapping):
        labels = value.get("labels")
        group = value.get("group")
        out = _labels_of(labels)
        return out + ((f"group:{group}",) if group else ())
    return (str(value),)


def _context(repo: str, base_ref: str, variables: Mapping[str, str], inputs: Mapping[str, Any]) -> dict:
    owner = repo.split("/")[0]
    return {
        "github": {
            "event_name": "pull_request", "repository": repo, "repository_owner": owner, "run_attempt": 1,
            "ref": "refs/pull/1/merge", "base_ref": base_ref, "head_ref": "lane/x", "actor": "someone",
            "event": {"action": "synchronize", "pull_request": {
                "number": 1, "draft": False, "labels": [],
                "head": {"ref": "lane/x", "repo": {"full_name": repo, "fork": False}},
                "base": {"ref": base_ref, "repo": {"full_name": repo}}}},
        },
        "vars": dict(variables), "inputs": dict(inputs), "secrets": {}, "env": {}, "needs": {}, "matrix": {},
        "strategy": {}, "runner": {}, "steps": {}, "job": {},
    }


def _matrix_rows(strategy: Any, ev) -> list[dict]:
    m = (strategy or {}).get("matrix") if isinstance(strategy, Mapping) else None
    if not isinstance(m, Mapping):
        return [{}]
    keys = {k: v for k, v in m.items() if k not in ("include", "exclude")}
    rows: list[dict] = [{}]
    for k, v in keys.items():
        if isinstance(v, str) and "${{" in v:
            return [{}]
        vals = v if isinstance(v, list) else [v]
        rows = [dict(r, **{k: x}) for r in rows for x in vals]
    for inc in m.get("include") or []:
        if isinstance(inc, Mapping):
            rows.append(dict(inc))
    return rows[:64] or [{}]


def expand(tree: Path, repo: str = "manaflow-ai/cmux", base_ref: str = "feat-cmux-next",
           variables: Mapping[str, str] | None = None, expr=None) -> list[Job]:
    """The jobs one same-repository pull request push queues, each with its rendered labels and weight."""
    expr = expr or _load_expr()
    variables = variables or {}
    wf_dir = tree / ".github" / "workflows"
    docs: dict[str, Any] = {}
    if wf_dir.is_dir():
        wf_names: list[str] = []
        with os.scandir(wf_dir) as it:
            for entry in it:
                n = entry.name
                if n.endswith((".yml", ".yaml")) and entry.is_file():
                    wf_names.append(n)
        wf_names.sort()
        for fname in wf_names:
            try:
                docs[fname] = _read_yaml(wf_dir / fname)
            except Exception as exc:  # noqa: BLE001  (a broken file is the PR's other checks' finding)
                docs[fname] = {"_error": str(exc)}
    jobs: list[Job] = []

    def walk(name: str, doc: Mapping, weight: float, inputs: Mapping[str, Any], depth: int) -> None:
        if depth > 4 or not isinstance(doc, Mapping):
            return
        call = _triggers(doc).get("workflow_call") or {}
        defaults = {k: (v or {}).get("default") for k, v in ((call or {}).get("inputs") or {}).items()} \
            if isinstance(call, Mapping) else {}
        merged = {**{k: v for k, v in defaults.items() if v is not None}, **inputs}
        ctx = _context(repo, base_ref, variables, merged)
        for job_id, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, Mapping):
                continue
            ev = expr.Evaluator(ctx, status={"success": lambda: True, "failure": lambda: False,
                                             "cancelled": lambda: False})
            cond = job.get("if")
            text = expr.condition_text(cond)
            if text is not None and not _DYNAMIC_IF_RE.search(text):
                try:
                    if not expr.check_condition(cond, ev):
                        continue
                except Exception:  # noqa: BLE001  (unreadable: assume it runs)
                    pass
            uses = job.get("uses")
            if isinstance(uses, str) and uses.startswith("./.github/workflows/"):
                child = uses.rsplit("/", 1)[-1].split("@")[0]
                with_ = {}
                for k, v in (job.get("with") or {}).items():
                    try:
                        with_[k] = expr.render(v, ev)
                    except Exception:  # noqa: BLE001
                        with_[k] = None
                walk(child, docs.get(child) or {}, weight, with_, depth + 1)
                continue
            if isinstance(uses, str):
                continue  # another repository's reusable workflow: not ours to route
            runs_on = job.get("runs-on")
            literal = _literals(runs_on)
            for row in _matrix_rows(job.get("strategy"), ev):
                ctx["matrix"] = row
                err = ""
                try:
                    if isinstance(runs_on, Mapping):
                        value = {k: expr.render(v, ev) if isinstance(v, str) else
                                 [expr.render(x, ev) for x in v] if isinstance(v, list) else v
                                 for k, v in runs_on.items()}
                    elif isinstance(runs_on, list):
                        value = [expr.render(x, ev) for x in runs_on]
                    else:
                        value = expr.render(runs_on, ev)
                    labels = _labels_of(value)
                except Exception as exc:  # noqa: BLE001
                    labels, err = ("<unrendered>",), f"{type(exc).__name__}: {exc}"[:200]
                rows = max(1, len(_matrix_rows(job.get("strategy"), ev)))
                jobs.append(Job(name, str(job_id), tuple(sorted({l.lower() for l in labels})),
                                weight / rows * (1 if rows == 1 else rows), literal, err))
                if rows == 1:
                    break
            ctx["matrix"] = {}

    for name, doc in docs.items():
        if not isinstance(doc, Mapping) or "_error" in doc:
            continue
        w = _pr_weight(doc)
        if w > 0:
            walk(name, doc, w, {}, 0)
    return jobs


# ---- runners -------------------------------------------------------------------------------------------------------
def load_census(path: str | None) -> list[dict] | None:
    if not path:
        return None
    data = json.loads(Path(path).read_text())
    runners = data.get("runners", data) if isinstance(data, Mapping) else data
    out = []
    for r in runners:
        labels = {(l.get("name") if isinstance(l, Mapping) else str(l)).lower() for l in r.get("labels") or []}
        out.append({"name": r.get("name"), "online": r.get("status") == "online", "busy": bool(r.get("busy")),
                    "labels": frozenset(labels), "group": r.get("runner_group_id")})
    return out


def serving(labels: tuple[str, ...], runners: list[dict], groups: set | None = None) -> list[dict]:
    want = {l for l in labels if not l.startswith("group:")}
    return [r for r in runners if r["online"] and want <= r["labels"]
            and (groups is None or r.get("group") is None or r.get("group") in groups)]


def kind_of(labels: tuple[str, ...], runners: list[dict] | None) -> str:
    if not labels:
        return "none"
    if "<unrendered>" in labels:
        return "unrendered"
    if runners is None:
        return "unknown"
    want = {l for l in labels if not l.startswith("group:")}
    if _elastic(tuple(want)):
        return "elastic"
    if any(want <= r["labels"] and r["online"] for r in runners):
        return "self-hosted"
    return "stranded"


# ---- replay --------------------------------------------------------------------------------------------------------
def replay(jobs: list[Job], runners: list[dict], durations: Mapping[str, float], push_rate: float, hours: float,
           seed: int = 7, background_busy: bool = True) -> dict[str, Any]:
    """Faster-than-real-time queue replay of HOURS of pushes at PUSH_RATE an hour. Runners are grouped by their
    label signature; a job starts on any free online runner that carries its labels, oldest waiting job first."""
    # Common random numbers: the push times, each job's draw and the census's busy runners each read their own stream,
    # so a head that adds, drops or reweights one job replays every other job's arrivals exactly as the base does. With
    # one shared stream (cmux#79390, 2026-12-12), a head whose only change was an elastic nscloud job's weight
    # (40.2 -> 34.4 a push) shifted every later draw and read as cmux-mac p95 1439 s -> 3213 s on unchanged jobs.
    rng = random.Random(f"{seed}|busy")
    push_rng = random.Random(f"{seed}|pushes")
    seen: dict[tuple, int] = defaultdict(int)
    job_rngs: list[random.Random] = []
    for j in jobs:
        key = (j.workflow, j.job, j.labels)
        job_rngs.append(random.Random(f"{seed}|{j.workflow}|{j.job}|{' '.join(j.labels)}|{seen[key]}"))
        seen[key] += 1
    sigs: dict[frozenset, int] = defaultdict(int)
    busy0: dict[frozenset, int] = defaultdict(int)
    for r in runners:
        if r["online"]:
            sigs[r["labels"]] += 1
            if background_busy and r["busy"]:
                busy0[r["labels"]] += 1
    sig_list = list(sigs)
    sig_idx = {s: i for i, s in enumerate(sig_list)}
    free_count = [sigs[s] for s in sig_list]
    label_keys = {j.labels for j in jobs}
    elastic_keys = {key for key in label_keys if _elastic(key)}
    jit_only = {key for key in label_keys if _owned_jit(key, runners)}
    sets: dict[tuple, list[int]] = {}
    for j in jobs:
        if j.labels not in sets:
            want = {l for l in j.labels if not l.startswith("group:")}
            sets[j.labels] = [i for i, s in enumerate(sig_list) if want <= s]
    serves: dict[int, list[tuple]] = defaultdict(list)
    for key, idxs in sets.items():
        for i in idxs:
            serves[i].append(key)
    queues: dict[tuple, deque] = {k: deque() for k in sets}
    stats = {k: {"jobs": 0, "waits": [], "max_depth": 0} for k in sets}
    # Pre-resolve each Job's duration once so arrivals/completions never format f-strings or eagerly call _guess().
    job_dur: dict[int, float] = {}
    for j in jobs:
        dkey = f"{j.workflow}|{j.job}"
        job_dur[id(j)] = durations[dkey] if dkey in durations else _guess(j)
    events: list[tuple[float, int, str, Any]] = []
    heappush = heapq.heappush
    heappop = heapq.heappop
    n = 0
    end = hours * 3600.0
    end3 = end * 3
    # the runners busy at census time free up over the first minutes, as their jobs end
    for s, b in busy0.items():
        i = sig_idx[s]
        take = min(b, free_count[i])
        free_count[i] -= take
        for _ in range(take):
            n += 1
            heappush(events, (rng.uniform(0, 600), n, "free", i))
    t = 0.0
    rate_per_s = push_rate / 3600.0
    while t < end:
        t += push_rng.expovariate(rate_per_s) if push_rate > 0 else end
        if t >= end:
            break
        for j, jrng in zip(jobs, job_rngs):
            if j.weight < 1 and jrng.random() >= j.weight:
                continue
            reps = int(j.weight) if j.weight >= 1 else 1
            for _ in range(reps):
                n += 1
                heappush(events, (t, n, "arrive", j))
    at_end: dict[tuple, int] | None = None
    while events:
        now, _, kind, obj = heappop(events)
        if at_end is None and now >= end:
            at_end = {k: len(q) for k, q in queues.items()}
        if kind == "arrive":
            j: Job = obj
            jlabels = j.labels
            st = stats[jlabels]
            st["jobs"] += 1
            if jlabels in elastic_keys:
                # a vendor or hosted pool scales on demand: it starts after its boot delay, holds no listed runner
                st["waits"].append(ELASTIC_BOOT_S)
                continue
            if jlabels in jit_only:
                # OWNED_JIT_ELASTIC: one JIT runner per queued job, so no listed runner bounds it
                st["waits"].append(OWNED_JIT_START_S)
                continue
            idxs = sets.get(jlabels)
            if not idxs:
                q = queues[jlabels]
                q.append(now)  # never served: stays in the backlog
                qlen = len(q)
                if qlen > st["max_depth"]:
                    st["max_depth"] = qlen
                continue
            started = False
            for i in idxs:
                if free_count[i] > 0:
                    free_count[i] -= 1
                    st["waits"].append(0.0)
                    n += 1
                    heappush(events, (now + job_dur[id(j)], n, "free", i))
                    started = True
                    break
            if not started:
                q = queues[jlabels]
                q.append((now, j))
                qlen = len(q)
                if qlen > st["max_depth"]:
                    st["max_depth"] = qlen
        else:
            i = obj
            best = None
            best_t = 0.0
            for key in serves.get(i, ()):
                q = queues[key]
                if q:
                    qt = q[0][0]
                    if best is None or qt < best_t:
                        best = key
                        best_t = qt
            if best is None or now > end3:
                free_count[i] += 1
                continue
            arrived, j = queues[best].popleft()
            stats[best]["waits"].append(now - arrived)
            n += 1
            heappush(events, (now + job_dur[id(j)], n, "free", i))
    if at_end is None:
        at_end = {k: len(q) for k, q in queues.items()}
    out = {}
    for key, s in stats.items():
        waits = sorted(s["waits"])
        left = len(queues[key])
        oldest_left = 0.0
        if left:
            first = queues[key][0]
            oldest_left = end * 3 - (first[0] if isinstance(first, tuple) else first)
        out[" ".join(key) or "<none>"] = {
            "jobs": s["jobs"], "servers": sum(sigs[sig_list[i]] for i in sets.get(key, [])),
            "p95_wait_s": round(waits[min(len(waits) - 1, math.ceil(0.95 * len(waits)) - 1)], 1) if waits else
            (end if s["jobs"] else 0.0),
            "max_wait_s": round(max(waits + [oldest_left]), 1) if (waits or left) else 0.0,
            "max_depth": s["max_depth"], "backlog_end": at_end.get(key, 0), "never_served": left,
        }
    return out


def _elastic(labels: tuple[str, ...]) -> bool:
    """A label set a vendor or GitHub-hosted pool serves: any of its labels names one (blacksmith-*, ubuntu-*, ...)."""
    return any(ELASTIC.match(l) for l in labels)


def _owned_jit(labels: tuple[str, ...], runners: list[dict]) -> bool:
    """OWNED_JIT_ELASTIC: at least one listed runner carries LABELS, and every one that does is a per-job JIT runner."""
    want = {l for l in labels if not l.startswith("group:")}
    carriers = [r for r in runners if want <= r["labels"]]
    return bool(carriers) and all(OWNED_JIT.search(str(r.get("name") or "")) for r in carriers)


def _guess(j: Job) -> float:
    name = f"{j.workflow} {j.job}".lower()
    if "overlay" in name or "fetch" in name:
        return 45.0
    if "plan" in name or "router" in name or "decide" in name:
        return 60.0
    return DEFAULT_DURATION_S


# ---- compare -------------------------------------------------------------------------------------------------------
LIVE_LIST = Path(".github") / "live-runner-labels.txt"


def live_labels(tree: Path) -> frozenset[str]:
    """The labels TREE's .github/live-runner-labels.txt lists (lower case), each with a live runner behind it.

    Leo, 2026-12-12 (paraphrased): stop making complexity; the label sprawl is one more failure point. A literal label
    the base tree already lists as live is no new routing decision: moving a job onto it adds no label, so
    new-literal-label leaves it to the capacity replay. Only the base's list counts, so a pull request cannot bless a
    label by listing it in the same change (tests/test_ci_runs_on_live_set.py holds the list to live runners)."""
    try:
        text = (tree / LIVE_LIST).read_text(encoding="utf-8")
    except OSError:
        return frozenset()
    return frozenset(line.strip().lower() for line in text.splitlines() if line.strip() and not line.startswith("#"))


def analyse(tree: Path, args, variables, runners, durations, expr) -> TreeResult:
    jobs = expand(tree, args.repo, args.base_ref, variables, expr)
    res = TreeResult(jobs, live=live_labels(tree))
    if runners is not None:
        res.replay = replay(jobs, runners, durations, args.push_rate, args.hours)
    return res


def _by_labels(jobs: Iterable[Job]) -> dict[tuple, float]:
    out: dict[tuple, float] = defaultdict(float)
    for j in jobs:
        out[j.labels] += j.weight
    return out


def _load(jobs: Iterable[Job], durations: Mapping[str, float] | None) -> dict[str, float]:
    """Runner-seconds a push asks of each label set (the replay's keys), with the replay's own durations."""
    out: dict[str, float] = defaultdict(float)
    for j in jobs:
        out[" ".join(j.labels) or "<none>"] += j.weight * (durations or {}).get(f"{j.workflow}|{j.job}", _guess(j))
    return out


def broad_labels(variables: Mapping[str, str]) -> set[str]:
    """Labels repository variables already name: a literal equal to one of them is not a new routing decision."""
    out: set[str] = set()
    for v in variables.values():
        try:
            parsed = json.loads(v)
        except (TypeError, ValueError):
            parsed = v
        stack = [parsed]
        while stack:
            x = stack.pop()
            if isinstance(x, Mapping):
                stack.extend(x.values())
            elif isinstance(x, list):
                stack.extend(x)
            elif isinstance(x, str):
                out.add(x.lower())
    return out


def compare(base: TreeResult, head: TreeResult, runners, variables, durations: Mapping[str, float] | None = None,
            push_rate: float = DEFAULT_PUSH_RATE) -> list[str]:
    findings: list[str] = []
    # 1. new literal self-hosted labels in runs-on text
    base_lits = {l.lower() for j in base.jobs for l in j.literal}
    known = broad_labels(variables) | GENERIC | base.live
    for j in head.jobs:
        for lit in j.literal:
            low = lit.lower()
            if low in base_lits or low in known or ELASTIC.match(low) or "${{" in lit:
                continue
            findings.append(f"new-literal-label: {j.workflow} job {j.job} writes the runner label '{lit}' in its "
                            "runs-on. Route through a repository variable (RUNNER_POOLS), so one variable change "
                            "reroutes every open pull request")
            base_lits.add(low)
    # 2. fan-out
    b, h = base.per_push, head.per_push
    if h - b >= FANOUT_ABS and (b == 0 or (h - b) / b >= FANOUT_REL):
        findings.append(f"fan-out: a pull request push queues {h:.0f} jobs on the head, {b:.0f} on the base "
                        f"(+{h - b:.0f})")
    if runners is None:
        return findings
    # 3. stranded and thin label sets the head feeds more
    bl, hl = _by_labels(base.jobs), _by_labels(head.jobs)
    for labels, w in sorted(hl.items(), key=lambda kv: -kv[1]):
        if w <= bl.get(labels, 0.0) + 1e-9:
            continue
        kind = kind_of(labels, runners)
        if kind == "stranded":
            findings.append(f"stranded: {w:.0f} jobs a push ask for [{', '.join(labels)}], which no listed runner "
                            "carries")
    # 4. queue regressions
    load_base, load_head = _load(base.jobs, durations), _load(head.jobs, durations)
    for key, hs in head.replay.items():
        bs = base.replay.get(key, {"p95_wait_s": 0.0, "backlog_end": 0, "jobs": 0})
        if bs["backlog_end"] >= BACKLOG_ABS:
            # SATURATED_BASE: the base replay never drains this queue, so its wait and backlog cannot tell the head
            added = load_head.get(key, 0.0) - load_base.get(key, 0.0)
            capacity = hs["servers"] * 3600.0 / push_rate if push_rate > 0 else 0.0
            if capacity and added > LOAD_SHARE * capacity:
                findings.append(
                    f"load: [{key}] ({hs['servers']} online runners, a queue the base replay already leaves "
                    f"{bs['backlog_end']} jobs behind on) gets {added:.0f} more runner-seconds a push, "
                    f"{added / capacity:.0%} of what those runners serve between two pushes")
            continue
        worse_wait = hs["p95_wait_s"] - bs["p95_wait_s"] > WAIT_P95_ABS_S and hs["p95_wait_s"] > WAIT_P95_FLOOR_S
        worse_backlog = hs["backlog_end"] - bs["backlog_end"] >= BACKLOG_ABS
        if worse_wait or worse_backlog:
            findings.append(
                f"queue: [{key}] ({hs['servers']} online runners) p95 wait {bs['p95_wait_s']:.0f}s -> "
                f"{hs['p95_wait_s']:.0f}s, oldest {bs.get('max_wait_s', 0):.0f}s -> {hs['max_wait_s']:.0f}s, "
                f"backlog at the end {bs['backlog_end']} -> {hs['backlog_end']} jobs, deepest queue "
                f"{hs['max_depth']} ({hs['jobs']} jobs over the replay)")
    return findings


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("cmd", choices=["compare", "run"])
    ap.add_argument("--base")
    ap.add_argument("--head")
    ap.add_argument("--tree")
    ap.add_argument("--census")
    ap.add_argument("--vars")
    ap.add_argument("--durations")
    ap.add_argument("--repo", default="manaflow-ai/cmux")
    ap.add_argument("--base-ref", default="feat-cmux-next")
    ap.add_argument("--push-rate", type=float, default=DEFAULT_PUSH_RATE)
    ap.add_argument("--hours", type=float, default=DEFAULT_HOURS)
    ap.add_argument("--expr-dir")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    expr = _load_expr(args.expr_dir)
    variables = json.loads(Path(args.vars).read_text()) if args.vars else {}
    variables = {k: (v if isinstance(v, str) else json.dumps(v)) for k, v in variables.items()}
    durations = json.loads(Path(args.durations).read_text()) if args.durations else {}
    runners = load_census(args.census)
    if args.cmd == "run":
        res = analyse(Path(args.tree or args.head or "."), args, variables, runners, durations, expr)
        out = {"jobs_per_push": round(res.per_push, 1), "replay": res.replay,
               "by_labels": {" ".join(k): round(v, 1) for k, v in sorted(_by_labels(res.jobs).items(),
                                                                         key=lambda kv: -kv[1])}}
        print(json.dumps(out, indent=1))
        return 0
    if not (args.base and args.head):
        ap.error("compare needs --base and --head")
    base = analyse(Path(args.base), args, variables, runners, durations, expr)
    head = analyse(Path(args.head), args, variables, runners, durations, expr)
    findings = compare(base, head, runners, variables, durations, args.push_rate)
    if args.json:
        print(json.dumps({"findings": findings, "jobs_per_push": [round(base.per_push, 1), round(head.per_push, 1)],
                          "head_replay": head.replay, "base_replay": base.replay}, indent=1))
    else:
        print(f"routing-sim: {base.per_push:.0f} -> {head.per_push:.0f} jobs a push; "
              f"{'census of ' + str(len(runners)) + ' runners' if runners is not None else 'no census'}; "
              f"{args.push_rate:g} pushes/h over {args.hours:g} h")
        for f in findings:
            print(f"FAIL {f}")
        if not findings:
            print("ok: no routing or capacity regression")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
