#!/usr/bin/env python3
"""nightly-sim: walk nightly.yml's job graph for a scenario, without a real nightly run.

Leo, 2026-12-10: "can't you guys do simulations of nightlies based off the workflow code so it breaks less and you can
iterate without needing a true nightly run to deal with things?"

A scenario (scenarios/*.json) names the runs (event, ref, head SHA, arrival minute, inputs), the published state (the
nightly-next tag and release marker), how nightly-next moves over time, repository variables, the runner labels with
a live runner or the controller's host capabilities, and which steps fail. For each run the simulator:
- evaluates the workflow's concurrency group and each job's (cancel-in-progress, the one-pending rule, queue: max);
- evaluates every job's `needs` and `if:` with GitHub's rules (success() over the whole needs chain, `.*` filters,
  loose `==`), its workflow/job runs-on expressions against live labels or controller host capabilities, and every
  step's `if:`, continue-on-error and outputs;
- runs the real decide step (scripts/ci/nightly-steps/decide.cjs) through decide_harness.cjs, and the real
  "Leave the build slot" script, with gh, curl and the signer and notary tools stubbed (stubs/);
- fails a step whose script is not in the tree with the shell's exit 127, as the runner would;
- reports which jobs run, skip or wait, whether a publish happens, and why not, then checks the invariants:
  a successful run either publishes or shows a skip reason; no two publishes race; the feed never moves backwards.

Every other step succeeds with the outputs scenarios/_baseline.json gives it (the normal path), unless the scenario
says otherwise. Modelled (not the real script): the publish gate refuses a build older than the feed, and the recheck
reads the feed. Usage: README.md beside this file.
"""
from __future__ import annotations

import argparse
import copy
import fnmatch
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import expr  # noqa: E402

REPO = HERE.parents[1]
DEFAULT_WORKFLOW = REPO / ".github" / "workflows" / "nightly.yml"
SCENARIOS = HERE / "scenarios"
PUBLISHERS = ("nightly-next-one", "publish-nightly")
DEFAULT_RUNNER_LABELS = ["cmux-linux"]
_VCPU_LABEL = re.compile(r"^(?:cmux-linux|cmux-owned-build-x64)-(\d+)vcpu$")
_VCPU_NEED = re.compile(r"^cmux-need-(\d+)c$")
_VCPU_ALIASES = {"cmux-s": 2, "cmux-m": 4, "cmux-l": 8, "cmux-xl": 16, "cmux-2xl": 32}


def label_vcpu(labels: list[str] | None) -> int:
    """The largest vCPU size LABELS name (cmux-*-Nvcpu, cmux-need-Nc, cmux-s..cmux-2xl), 0 for none."""
    required = 0
    for label in labels or []:
        match = _VCPU_LABEL.match(str(label)) or _VCPU_NEED.match(str(label))
        cores = int(match.group(1)) if match else _VCPU_ALIASES.get(str(label), 0)
        required = max(required, cores)
    return required


def vcpu_fits(labels: list[str] | None, ncpu: int) -> bool:
    """Return whether the largest size named by LABELS fits on a host with NCPU."""
    return label_vcpu(labels) <= ncpu
# Steps whose real script runs (gh, curl and the signer tools stubbed). one-job.sh `paths` ("Point the signing steps
# at the build products") reads decide's variants: cmux-infra 18fbf09826 made decide name ["arm64","x86_64"] for
# nightly-next while `paths` takes one thin variant, and every GitHub-path NIGHTLY failed there on 12-10 (run
# 48675782291). Driven, the normal-publish scenario fails with that message (tests/test_nightly_sim_scenarios.py).
DRIVEN_SCRIPTS = ("resolve-leave-build-slot.sh", "one-job.sh\" paths")
LEASE_SCRIPT = "publish-lease.sh lock"


_YAML_LOADER = None
_YAML_MOD = None


def _get_yaml():
    global _YAML_MOD, _YAML_LOADER
    if _YAML_MOD is None:
        vendor = str(REPO / "scripts" / "ci" / "_vendor")
        if vendor not in sys.path:
            sys.path.insert(0, vendor)
        import yaml  # noqa: PLC0415
        _YAML_MOD = yaml
        _YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
    return _YAML_MOD, _YAML_LOADER


def load_yaml_text(text: str) -> dict:
    yaml_mod, loader = _get_yaml()
    return yaml_mod.load(text, Loader=loader)


def load_yaml(path: Path) -> dict:
    return load_yaml_text(path.read_text())


def deep_merge(base: Any, over: Any) -> Any:
    if isinstance(base, dict) and isinstance(over, dict):
        out = dict(base)
        for k, v in over.items():
            out[k] = deep_merge(base.get(k), v) if k in base else copy.deepcopy(v)
        return out
    return copy.deepcopy(over)


def load_scenario(path: Path) -> dict:
    raw = json.loads(path.read_text())
    own_name = raw.get("name", path.stem)
    data = dict(raw)
    parent = data.pop("extends", "_baseline.json" if path.name != "_baseline.json" else None)
    if parent:
        data = deep_merge(load_scenario(path.parent / parent), data)
    data["name"] = own_name
    return data


# ---------------------------------------------------------------- world ----
# No network: anything not stubbed fails fast, as an unreachable service does, and with no retry sleeps.
# nightly_version.py retries a transit failure after 2, 5 and 10 s; decide reads the feed through it (cmux#79982),
# so every simulated decide slept 17 s and nightly-sim ran 5 min instead of 10 s (runs 48722265488, 48722650397).
NO_NETWORK = {"HTTPS_PROXY": "http://127.0.0.1:9", "HTTP_PROXY": "http://127.0.0.1:9",
              "https_proxy": "http://127.0.0.1:9", "http_proxy": "http://127.0.0.1:9",
              "NO_PROXY": "", "no_proxy": "",
              "ALL_PROXY": "http://127.0.0.1:9", "all_proxy": "http://127.0.0.1:9",
              "CMUX_NIGHTLY_FEED_RETRY_DELAYS": ""}


class World:
    """What GitHub, the feed and the branches hold, over simulated minutes."""

    def __init__(self, sc: dict):
        st = sc.get("state", {})
        self.commits: list[str] = list(sc.get("commits", []))
        self.feed_sha: str = st.get("published_sha", "")
        self.tag_sha: str = st.get("tag_sha", self.feed_sha)
        self.published_age_hours: float = st.get("published_commit_age_hours", 5)
        self.timeline = sorted(sc.get("refs_timeline", []), key=lambda e: e["at"])
        self.base_refs: dict[str, str] = dict(sc.get("refs", {}))
        self.publishes: list[dict] = []

    def ref_at(self, name: str, t: float) -> str:
        sha = self.base_refs.get(name, "")
        for e in self.timeline:
            if e["at"] <= t and e["ref"] == name:
                sha = e["sha"]
        return sha

    def order(self, sha: str) -> int:
        for i, c in enumerate(self.commits):
            if sha and (c.startswith(sha) or sha.startswith(c)):
                return i
        return -1


# ----------------------------------------------------------------- data ----
@dataclass
class Run:
    rid: str
    spec: dict
    arrival: float
    run_id: int
    group: str = ""
    state: str = "new"  # new pending running done
    cancelled: bool = False
    cancel_reason: str = ""
    started: float | None = None
    jobs: dict[str, "JobState"] = field(default_factory=dict)
    annotations: list[dict] = field(default_factory=list)
    calls: list[str] = field(default_factory=list)


@dataclass
class JobState:
    name: str
    state: str = "new"  # new waiting running done
    result: str = ""  # success failure cancelled skipped
    outputs: dict = field(default_factory=dict)
    start: float | None = None
    end: float | None = None
    group: str = ""
    why: str = ""
    steps: list[dict] = field(default_factory=list)
    ran_lease: bool = False


class Sim:
    def __init__(self, workflow: dict, scenario: dict, root: Path, horizon: float = 24 * 60,
                 decide_path: Path | None = None):
        self.wf = workflow
        self.sc = scenario
        self.root = root
        self.decide_path = decide_path
        self.world = World(scenario)
        self.horizon = horizon
        self.jobs: dict[str, dict] = {k: v for k, v in workflow["jobs"].items() if isinstance(v, dict)}
        self.needs = {k: self._needs_of(v) for k, v in self.jobs.items()}
        self.ancestors = {k: self._ancestors(k) for k in self.jobs}
        self.runs: list[Run] = []
        base_id = 900000
        for i, spec in enumerate(scenario["runs"]):
            self.runs.append(Run(spec.get("id", f"r{i}"), spec, float(spec.get("at", 0)),
                                 int(spec.get("run_id", base_id + i)), jobs={k: JobState(k) for k in self.jobs}))
        self.groups: dict[str, dict] = {}  # group -> {"holder": (run, job|None), "pending": [...]}
        self.missing = set(scenario.get("missing_files", []))
        runners = scenario.get("runners") or {}
        self.live_labels = runners.get("labels") if isinstance(runners, dict) else None
        # `runners.labels` is the original simulator schema.  Newer controller
        # snapshots describe the hosts that can serve a label and the capacity
        # each host can fit.  Keep the distinction between an omitted host list
        # (all labels are live, as before) and an explicitly empty one (nothing
        # can start).
        self.runner_hosts = self._runner_hosts(scenario)
        ram_by_job = runners.get("ram_gib_by_job", {}) if isinstance(runners, dict) else {}
        if not isinstance(ram_by_job, dict) or (ram_by_job and self.runner_hosts is None):
            raise ValueError("runner ram_gib_by_job requires a job mapping and explicit hosts")
        self.ram_by_job = {
            name: self._positive_ram_gib(value, f"job {name}") for name, value in ram_by_job.items()
        }
        unknown_jobs = self.ram_by_job.keys() - self.jobs.keys()
        if unknown_jobs:
            raise ValueError(f"runner ram_gib_by_job names unknown jobs: {', '.join(sorted(unknown_jobs))}")
        self.runner_claims: dict[int, dict] = {}
        for host in self.runner_hosts or []:
            if "slots" in host and (type(host["slots"]) is not int or host["slots"] < 1):
                raise ValueError("runner slots must be a positive integer")
            host["occupied"] = 0
            if "ram_gib" in host:
                host["ram_gib"] = self._positive_ram_gib(host["ram_gib"], "runner host")
            ready = self._vcpu_number(host.get("available_at", 0))
            if ready is None or not math.isfinite(ready) or ready < 0:
                raise ValueError(f"invalid runner available_at for {host.get('name', 'unnamed host')}")
            host["available_at"] = ready
        self.controller_labels = self._controller_key_labels(scenario)
        # Per-job controller key_labels ({"build": [...]} or {"jobs": {...}}): the labels the controller recorded
        # for a job whose runs-on cannot be rendered offline (e.g. it names a needs output).
        self.runner_config = runners if isinstance(runners, dict) else {}
        controller = scenario.get("controller") if isinstance(scenario.get("controller"), dict) else {}
        self.controller_key_labels = next((m for m in (controller.get("key_labels"), self.runner_config.get("key_labels"),
                                                       scenario.get("key_labels")) if isinstance(m, dict)), {})

    # --- graph
    @staticmethod
    def _needs_of(job: dict) -> list[str]:
        n = job.get("needs") or []
        return [n] if isinstance(n, str) else list(n)

    def _ancestors(self, name: str) -> set[str]:
        seen: set[str] = set()
        stack = list(self.needs.get(name, []))
        while stack:
            n = stack.pop()
            if n in seen or n not in self.jobs:
                continue
            seen.add(n)
            stack.extend(self.needs.get(n, []))
        return seen

    # --- contexts
    def inputs_of(self, run: Run) -> dict:
        on = self.wf.get("on", self.wf.get(True)) or {}
        if run.spec["event"] != "workflow_dispatch":
            return {}
        defs = ((on.get("workflow_dispatch") or {}).get("inputs")) or {}
        out = {}
        for k, d in defs.items():
            v = (d or {}).get("default")
            if (d or {}).get("type") == "boolean":
                v = v in (True, "true")
            elif v is None:
                v = ""
            out[k] = v
        for k, v in (run.spec.get("inputs") or {}).items():
            out[k] = v
        return out

    def github_of(self, run: Run) -> dict:
        ref = run.spec.get("ref", "refs/heads/nightly-next")
        event = {"inputs": self.inputs_of(run)} if run.spec["event"] == "workflow_dispatch" else {}
        if run.spec.get("schedule"):
            event["schedule"] = run.spec["schedule"]
        return {
            "event_name": run.spec["event"], "ref": ref, "ref_name": ref.rsplit("/", 1)[-1],
            "sha": run.spec["sha"], "run_id": str(run.run_id), "run_attempt": str(run.spec.get("attempt", 1)),
            "run_number": "1", "repository": "manaflow-ai/cmux", "repository_owner": "manaflow-ai",
            "workspace": "/sim/work", "token": "***", "server_url": "https://github.com", "event": event,
            "actor": "sim", "workflow": self.wf.get("name", "nightly"),
        }

    def ctx(self, run: Run, job: str | None = None, steps: dict | None = None, env: dict | None = None,
            runner: dict | None = None) -> dict:
        c = {
            "github": self.github_of(run), "inputs": self.inputs_of(run),
            "vars": self.sc.get("vars", {}), "secrets": _Secrets(self.sc.get("missing_secrets", [])),
            "env": env or {}, "runner": runner or {}, "matrix": {}, "strategy": {}, "job": {},
        }
        if job:
            c["needs"] = {n: {"result": run.jobs[n].result, "outputs": run.jobs[n].outputs}
                          for n in self.needs[job] if n in run.jobs}
        if steps is not None:
            c["steps"] = steps
        return c

    def evaluator(self, run: Run, c: dict, status: dict) -> expr.Evaluator:
        return expr.Evaluator(c, status, hash_files=self._hash_files)

    def _hash_files(self, patterns: list[str]) -> str:
        for p in patterns:
            if p not in self.missing and (self.root / p).exists():
                return "simhash"
        return ""

    # --- concurrency
    def _group_free(self, group: str) -> bool:
        g = self.groups.get(group)
        return not g or g.get("holder") is None

    def _acquire(self, group: str, owner) -> None:
        self.groups.setdefault(group, {"holder": None, "pending": []})["holder"] = owner

    def _release(self, group: str) -> None:
        if group in self.groups:
            self.groups[group]["holder"] = None

    # --- the loop
    def simulate(self, *, max_ticks: int = 100000) -> None:
        if not math.isfinite(self.horizon) or self.horizon < 0:
            raise ValueError("simulation horizon must be finite and nonnegative")
        if type(max_ticks) is not int or max_ticks <= 0:
            raise ValueError("simulation tick budget must be a positive integer")
        t = 0.0
        for _ in range(max_ticks):
            progressed = self._tick(t)
            if progressed:
                continue
            nxt = [r.arrival for r in self.runs if r.state == "new" and r.arrival > t]
            for r in self.runs:
                nxt += [j.end for j in r.jobs.values() if j.state == "running" and j.end is not None and j.end > t]
            nxt += [e["at"] for e in self.world.timeline if e["at"] > t]
            if any(j.state == "waiting" and j.why.startswith("queued: eligible runner")
                   for r in self.runs if not r.cancelled for j in r.jobs.values()):
                nxt += [h["available_at"] for h in self.runner_hosts or [] if h["available_at"] > t]
            if not nxt:
                self.stop_reason = "quiescent"
                break
            next_t = min(nxt)
            if next_t > self.horizon:
                t = self.horizon
                self.stop_reason = "horizon"
                break
            t = next_t
        else:
            self.end_time = t
            self.stop_reason = "tick_budget"
            raise RuntimeError(f"simulation tick budget {max_ticks} exhausted at minute {t:g}")
        self.end_time = t

    def _tick(self, t: float) -> bool:
        progressed = False
        # finish jobs
        for run in self.runs:
            for js in run.jobs.values():
                if js.state == "running" and js.end is not None and js.end <= t:
                    js.state = "done"
                    self._release_runner(js)
                    if js.group:
                        self._release(js.group)
                    self._after_job(run, js, t)
                    progressed = True
        # arrivals and the workflow concurrency group
        for run in self.runs:
            if run.state == "new" and run.arrival <= t:
                run.group = self._render_top(run, (self.wf.get("concurrency") or {}).get("group", ""))
                cip = expr.truthy(self._render_top(run, (self.wf.get("concurrency") or {}).get("cancel-in-progress", False)))
                run.state = "pending"
                g = self.groups.setdefault(run.group, {"holder": None, "pending": []})
                if run.group and g["holder"] is not None and cip:
                    old = g["holder"][0]
                    self._cancel(old, t, f"cancelled by run {run.rid} (cancel-in-progress, group {run.group})")
                    self._release(run.group)
                if run.group:
                    for old in list(g["pending"]):
                        self._cancel(old, t, f"cancelled while pending: run {run.rid} is a newer pending run in "
                                             f"group {run.group} (GitHub keeps one pending run per group)")
                        g["pending"].remove(old)
                    g["pending"].append(run)
                progressed = True
        for run in self.runs:
            if run.state == "pending" and not run.cancelled:
                g = self.groups.get(run.group) if run.group else None
                if not run.group or g["holder"] is None:
                    if g:
                        g["pending"].remove(run)
                        self._acquire(run.group, (run, None))
                    run.state = "running"
                    run.started = t
                    progressed = True
        # start jobs
        for run in self.runs:
            if run.state != "running":
                continue
            for name, job in self.jobs.items():
                js = run.jobs[name]
                if js.state not in ("new", "waiting"):
                    continue
                deps = [run.jobs[n] for n in self.needs[name] if n in run.jobs]
                if any(d.state != "done" for d in deps):
                    continue
                if self._start_job(run, name, job, js, t):
                    progressed = True
            if all(j.state == "done" for j in run.jobs.values()):
                run.state = "done"
                if run.group:
                    g = self.groups.get(run.group)
                    if g and g["holder"] and g["holder"][0] is run:
                        self._release(run.group)
                progressed = True
        return progressed

    def _render_top(self, run: Run, value: Any) -> Any:
        ev = self.evaluator(run, self.ctx(run), {"success": lambda: True, "failure": lambda: False,
                                                 "cancelled": lambda: run.cancelled})
        return expr.render(value, ev)

    def _cancel(self, run: Run, t: float, reason: str) -> None:
        if run.cancelled:
            return
        run.cancelled = True
        run.cancel_reason = reason
        if run.state == "pending":
            run.state = "done"
            for js in run.jobs.values():
                js.state, js.result, js.why = "done", "cancelled", "the run was cancelled before it started"
        for js in run.jobs.values():
            if js.state not in ("running", "waiting"):
                continue
            # A pending concurrency waiter is not the holder. Remove its own
            # queue entry, but never release another run's active claim.
            if js.group:
                g = self.groups.get(js.group)
                if g:
                    g["pending"][:] = [p for p in g["pending"]
                                       if not (isinstance(p, tuple) and p[0] is run and p[1] is js)]
                    holder = g.get("holder")
                    if holder and holder[0] is run and holder[1] is js:
                        self._release(js.group)
            self._release_runner(js)
            js.state, js.result, js.end = "done", "cancelled", t
            # Outputs were computed at simulated job start. A job which
            # never reached completion has no modeled completed receipt.
            # Keep outputs of previously completed jobs intact.
            js.outputs = {}
            js.why = reason

    def _release_runner(self, js: JobState) -> None:
        host = self.runner_claims.pop(id(js), None)
        if host is not None:
            host["occupied"] -= 1

    def _job_status(self, run: Run, name: str) -> dict:
        anc = self.ancestors[name]
        return {
            "success": lambda: all(run.jobs[a].result == "success" for a in anc) and not run.cancelled,
            "failure": lambda: any(run.jobs[a].result == "failure" for a in anc),
            "cancelled": lambda: run.cancelled,
        }

    def _start_job(self, run: Run, name: str, job: dict, js: JobState, t: float) -> bool:
        over = self._override(run, "jobs", name)
        c = self.ctx(run, name)
        ev = self.evaluator(run, c, self._job_status(run, name))
        if js.state == "new":
            try:
                ok = expr.check_condition(job.get("if"), ev)
            except expr.ExprError as error:
                js.state, js.result, js.why = "done", "failure", f"if: could not be evaluated: {error}"
                return True
            if not ok:
                js.state, js.result, js.end = "done", "skipped", t
                js.why = self.explain_false(run, name)
                return True
        # A job can supersede a running job before it obtains a runner.
        # Evaluate only on first admission: polling a queued job must never
        # preempt a newer holder. Workflow cancellation is handled separately.
        if js.state == "new" and job.get("concurrency"):
            conc = job["concurrency"]
            if isinstance(conc, dict):
                group = str(expr.render(conc.get("group", ""), ev))
                cancel = expr.truthy(expr.render(conc.get("cancel-in-progress", False), ev))
                g = self.groups.get(group) if group else None
                if cancel and g and g["holder"]:
                    old_run, old_js = g["holder"]
                    if old_js is not None and old_js.state == "running":
                        old_js.state, old_js.result, old_js.end = "done", "cancelled", t
                        old_js.outputs = {}
                        old_js.why = f"cancelled by {run.rid}/{name} (job group {group})"
                        self._release_runner(old_js)
                        self._release(group)
        waiting_for_runner = js.state == "waiting" and js.why.startswith("queued:")
        if waiting_for_runner and run.cancelled:
            js.state, js.result, js.end = "done", "cancelled", t
            js.why = run.cancel_reason
            return True
        host = None
        if not waiting_for_runner or js.why.startswith("queued: eligible runner"):
            labels, resolution = self._resolve_labels(run, name, job, ev)
            host, route_reason = self._runner_route(name, job, run, ev, labels, t)
            if route_reason:
                changed = js.state != "waiting" or js.why != route_reason
                js.state, js.why = "waiting", route_reason
                return changed
            if js.state == "new" or waiting_for_runner:
                js.why = resolution
        elif waiting_for_runner:
            return False
        # job concurrency: one holder; one pending job per group (an older pending one is cancelled) unless queue: max
        conc = job.get("concurrency")
        if conc:
            conc = {"group": conc} if isinstance(conc, str) else conc
            group = js.group or str(expr.render(conc.get("group", ""), ev))
            js.group = group
            queue_max = str(conc.get("queue", "")) == "max"
            g = self.groups.setdefault(group, {"holder": None, "pending": []})
            first = not g["pending"] or g["pending"][0][1] is js
            if g["holder"] is None and first:
                if g["pending"] and g["pending"][0][1] is js:
                    g["pending"].pop(0)
                self._acquire(group, (run, js))
            else:
                if any(p[1] is js for p in g["pending"]):
                    return False
                if not queue_max:
                    for old_run, old_js in list(g["pending"]):
                        old_js.state, old_js.result, old_js.end = "done", "cancelled", t
                        old_js.why = (f"cancelled while pending in job group {group}: {run.rid}'s {name} is newer "
                                      "(GitHub keeps one pending job per group)")
                        old_js.group = ""
                        g["pending"].remove((old_run, old_js))
                        self._after_job(old_run, old_js, t)
                g["pending"].append((run, js))
                holder = g["holder"][0].rid if g["holder"] else "an earlier pending job"
                js.state = "waiting"
                js.why = f"waiting for concurrency group {group} (held by {holder})"
                return True
        if js.why.startswith("waiting for concurrency group"):
            js.why = ""
        if host is not None and "slots" in host:
            host["occupied"] += 1
            self.runner_claims[id(js)] = host
        js.state, js.start = "running", t
        duration = float(over.get("duration", self.sc.get("durations", {}).get(name, 1)))
        if not math.isfinite(duration) or duration < 0:
            raise ValueError(f"invalid simulation duration for job {name}: {duration}")
        js.end = t + duration
        # A job-level deadline starts when the job acquires a runner, not
        # when it first queues. We model whole-job duration, not individual
        # step timestamps, so an overrun cannot claim successful outputs or
        # execute driven step scripts whose completion is unproven.
        if "timeout-minutes" in job:
            raw_timeout = expr.render(job["timeout-minutes"], ev)
            try:
                timeout = float(raw_timeout)
            except (TypeError, ValueError) as error:
                raise ValueError(f"invalid timeout-minutes for job {name}: {raw_timeout!r}") from error
            if isinstance(raw_timeout, bool) or not math.isfinite(timeout) or timeout <= 0:
                raise ValueError(f"invalid timeout-minutes for job {name}: {raw_timeout!r}")
            if duration > timeout:
                js.end = t + timeout
                js.result = "failure"
                js.outputs = {}
                js.why = f"job exceeded timeout-minutes ({timeout:g}); modeled duration {duration:g}"
                return True
        if "result" in over and "steps" not in over:
            js.result = over["result"]
            js.outputs = self._fill(run, over.get("outputs", {}))
            js.why = over.get("why", "result set by the scenario")
            if over.get("annotation"):
                run.annotations.append({"job": name, "level": "notice", "message": over["annotation"]})
        elif job.get("uses"):
            js.result = "success"
            js.outputs = self._fill(run, over.get("outputs", {}))
        else:
            self._run_steps(run, name, job, js, t)
            if "outputs" in over:
                js.outputs.update(self._fill(run, over["outputs"]))
        return True

    @staticmethod
    def _label_list(value: Any) -> list[str]:
        if value is None or isinstance(value, bool):
            return []
        if isinstance(value, str):
            return [value]
        if isinstance(value, dict):
            value = value.get("labels", value.get("key_labels", []))
        if isinstance(value, (list, tuple, set)):
            return [expr.to_string(v) for v in value if expr.to_string(v)]
        return [expr.to_string(value)] if expr.to_string(value) else []

    @classmethod
    def _controller_key_labels(cls, scenario: dict) -> list[str]:
        runners = scenario.get("runners") if isinstance(scenario.get("runners"), dict) else {}
        controller = scenario.get("controller") if isinstance(scenario.get("controller"), dict) else {}
        candidates = (
            scenario.get("controller_key_labels"),
            scenario.get("key_labels"),
            controller.get("key_labels"),
            controller.get("keys"),
            controller.get("labels"),
            controller.get("key"),
            runners.get("controller_key_labels"),
            runners.get("key_labels"),
            runners.get("controller"),
        )
        for candidate in candidates:
            labels = cls._label_list(candidate)
            if labels:
                return labels
            if isinstance(candidate, dict):
                for value in candidate.values():
                    labels = cls._label_list(value)
                    if labels:
                        return labels
        return []

    @classmethod
    def _runner_hosts(cls, scenario: dict) -> list[dict] | None:
        runners = scenario.get("runners")
        source = None
        if isinstance(runners, dict) and "hosts" in runners:
            source = runners["hosts"]
        elif "hosts" in scenario:
            source = scenario["hosts"]
        if source is None:
            return None
        if isinstance(source, dict):
            items = []
            for name, spec in source.items():
                if isinstance(spec, dict):
                    item = dict(spec)
                else:
                    item = {"served_labels": spec}
                item.setdefault("name", name)
                items.append(item)
            source = items
        if not isinstance(source, list):
            return []
        return [dict(host) for host in source if isinstance(host, dict)]

    def _runs_on_value(self, run: Run, job: dict, ev) -> Any:
        return self._render_runs_on(job, ev)[0]

    def _render_runs_on(self, job: dict, ev) -> tuple[Any, str | None]:
        # A job-level value wins over the workflow default.  Both are rendered
        # here so a top-level expression gets the same GitHub context as a job
        # expression, including inputs and needs.
        value = job["runs-on"] if "runs-on" in job else self.wf.get("runs-on")
        try:
            return expr.render(value, ev), None
        except expr.ExprError as error:
            return None, str(error)

    def _recorded_labels(self, run: Run, name: str, job: dict) -> list[str]:
        sources = [job.get("labels")]
        for spec in (run.spec, self.sc):
            for key in ("labels", "recorded_labels"):
                value = spec.get(key)
                if isinstance(value, dict):
                    sources.extend((value.get(name), value.get(job.get("name"))))
                else:
                    sources.append(value)
            jobs = spec.get("jobs")
            if isinstance(jobs, dict):
                override = jobs.get(name)
                if isinstance(override, dict):
                    sources.append(override.get("labels"))
        for value in sources:
            labels = self._label_list(value)
            if labels:
                return labels
        return []

    def _controller_job_labels(self, run: Run, name: str, job: dict) -> list[str]:
        mapping = self.controller_key_labels
        if isinstance(mapping.get("jobs"), dict):
            mapping = mapping["jobs"]
        workflow = run.spec.get("workflow") or self.wf.get("name") or ""
        keys = [job.get("key"), run.spec.get("key"), name, job.get("name")]
        if workflow:
            keys.extend((f"{workflow}|{name}", f"{workflow}:{name}"))
        for key in keys:
            if key is None or not isinstance(key, str):
                continue
            labels = self._label_list(mapping.get(key))
            if labels:
                return labels
        return []

    def _resolve_labels(self, run: Run, name: str, job: dict, ev) -> tuple[list[str], str]:
        """Labels for JOB and, when runs-on could not be rendered, a note on where they came from instead:
        rendered runs-on, then recorded labels, then the controller's key_labels for the job, then its global
        key labels, then DEFAULT_RUNNER_LABELS when runs-on failed to render."""
        value, workflow_error = self._render_runs_on(job, ev)
        if isinstance(value, dict):
            value = value.get("labels", value.get("key_labels", []))
        labels = self._label_list(value)
        if labels:
            return labels, ""
        labels = self._recorded_labels(run, name, job)
        if labels:
            return labels, ""
        labels = self._controller_job_labels(run, name, job) or list(self.controller_labels)
        if labels:
            if workflow_error:
                return labels, f"runs-on unresolved ({workflow_error}); using controller key_labels"
            return labels, ("runs-on unresolved; using controller key_labels"
                            if "runs-on" in job or "runs-on" in self.wf else "")
        if workflow_error:
            return list(DEFAULT_RUNNER_LABELS), f"runs-on unresolved ({workflow_error}); using default labels"
        return [], ""

    def _labels(self, run: Run, name: str, job: dict, ev) -> list[str]:
        return self._resolve_labels(run, name, job, ev)[0]

    @staticmethod
    def _label_is_served(label: str, served: list[str]) -> bool:
        if any(label == value or fnmatch.fnmatch(label, value) for value in served):
            return True
        # Size labels route by capacity: an alias or cmux-need-Nc is a size request any host may meet, and
        # cmux-linux-16vcpu is served by a host that serves cmux-linux or another cmux-linux-*vcpu size.
        if label in _VCPU_ALIASES or _VCPU_NEED.match(label):
            return True
        match = _VCPU_LABEL.match(label)
        if not match:
            return False
        prefix = label.rsplit("-", 1)[0]
        return prefix in served or any(item.startswith(prefix + "-") for item in served)

    @staticmethod
    def _vcpu_number(value: Any) -> float | None:
        if isinstance(value, bool):
            return None
        if isinstance(value, (int, float)):
            return float(value)
        if isinstance(value, str):
            try:
                return float(value.strip())
            except ValueError:
                return None
        return None

    @classmethod
    def _positive_ram_gib(cls, value: Any, subject: str) -> float:
        number = cls._vcpu_number(value)
        if number is None or not math.isfinite(number) or number <= 0:
            raise ValueError(f"invalid ram_gib for {subject}: expected a positive finite value")
        return number

    def _required_vcpu(self, job: dict, rendered_runs_on: Any, labels: list[str]) -> float | None:
        candidates = []
        if isinstance(rendered_runs_on, dict):
            candidates.extend(rendered_runs_on.get(k) for k in ("vcpu", "vcpus", "vcpu_required", "required_vcpu"))
        candidates.extend(job.get(k) for k in ("vcpu", "vcpus", "vcpu_required", "required_vcpu"))
        runners = self.sc.get("runners") if isinstance(self.sc.get("runners"), dict) else {}
        candidates.extend(runners.get(k) for k in ("vcpu", "vcpus", "vcpu_required", "required_vcpu"))
        for candidate in candidates:
            number = self._vcpu_number(candidate)
            if number is not None:
                return number
        found = []
        for label in labels:
            found.extend(float(m.group(1)) for m in re.finditer(r"(?:^|[-_])(\d+)vcpu(?:s)?(?:[-_]|$)", label,
                                                                flags=re.IGNORECASE))
        named = label_vcpu(labels)
        if named:
            found.append(float(named))
        return max(found) if found else None

    def _host_vcpu_fits(self, host: dict, required: float | None) -> bool:
        fit = host.get("vcpu_fits")
        if fit is None:
            fit = host.get("vcpu", host.get("vcpus", host.get("ncpu")))
        if isinstance(fit, dict):
            for key in ("fits", "fit", "ok", "available"):
                if key in fit and isinstance(fit[key], bool):
                    return fit[key]
            for key in ("vcpu", "vcpus", "capacity", "max"):
                if key in fit:
                    fit = fit[key]
                    break
        if isinstance(fit, bool):
            return fit
        capacity = self._vcpu_number(fit)
        if capacity is None:
            return True
        return required is None or capacity >= required

    def _runner_route(self, name: str, job: dict, run: Run, ev, labels: list[str],
                      t: float) -> tuple[dict | None, str | None]:
        if self.runner_hosts is not None:
            rendered = self._runs_on_value(run, job, ev)
            required = self._required_vcpu(job, rendered, labels)
            label_missing = []
            matching_labels = False
            matching_cpu = False
            ram = self.ram_by_job.get(name)
            next_ready = math.inf
            busy = False
            for host in self.runner_hosts:
                served = self._label_list(host.get("served_labels", host.get("labels", [])))
                missing = [label for label in labels if not self._label_is_served(label, served)]
                if missing:
                    label_missing.extend(missing)
                    continue
                matching_labels = True
                if not self._host_vcpu_fits(host, required):
                    continue
                matching_cpu = True
                # A scenario with a measured RAM floor cannot assume an unknown slot fits.
                if ram is not None and (host.get("ram_gib") or 0) < ram:
                    continue
                ready = host["available_at"]
                if ready <= t:
                    if "slots" not in host or host["occupied"] < host["slots"]:
                        return host, None
                    busy = True
                    continue
                next_ready = min(next_ready, ready)
            if math.isfinite(next_ready):
                return None, f"queued: eligible runner becomes available at simulated minute {next_ready:g}"
            if busy:
                return None, "queued: eligible runner slots are busy"
            if matching_cpu and ram is not None:
                return None, f"queued: no label- and vCPU-matched runner has known RAM >= {ram:g} GiB"
            if labels and label_missing and not matching_labels:
                missing = sorted(set(label_missing))
                return None, f"queued: no live runner serves label(s) {missing} (scenario hosts served_labels)"
            if required is not None:
                return None, f"queued: no live runner fits requested vCPU {required:g} (scenario hosts vcpu_fits)"
            return None, f"queued: no live runner serves labels {labels} (scenario hosts served_labels)"
        if self.live_labels is not None and labels and not all(
                any(fnmatch.fnmatch(l, pat) for pat in self.live_labels) for l in labels):
            return None, f"queued: no live runner has label {labels} (scenario runners)"
        return None, None

    def _after_job(self, run: Run, js: JobState, t: float) -> None:
        if js.name in PUBLISHERS and published(js):
            sha = js.outputs.get("build_sha") or run.spec["sha"]
            # The final gate and the recheck run near the job's end: read the feed as it is now (modelled).
            feed = self.world.feed_sha
            if feed == sha:
                js.outputs["already_published"] = "true"
                run.annotations.append({"job": js.name, "level": "notice",
                                        "message": f"{sha[:9]} is already in the feed (modelled recheck)"})
                return
            if feed and self.world.order(feed) > self.world.order(sha) >= 0:
                js.outputs["refused"] = "true"
                js.outputs["refusal_reason"] = f"the feed already has {feed[:9]}, newer than {sha[:9]} (modelled gate)"
                run.annotations.append({"job": js.name, "level": "warning", "message": js.outputs["refusal_reason"]})
                return
            self.world.publishes.append({"run": run.rid, "job": js.name, "sha": sha, "start": js.start,
                                         "end": js.end, "group": js.group, "lease": js.ran_lease,
                                         "feed_before": self.world.feed_sha})
            self.world.feed_sha = sha
            self.world.tag_sha = sha

    # --- steps
    def _override(self, run: Run, kind: str, name: str) -> dict:
        out = dict((self.sc.get(kind) or {}).get(name) or {})
        out.update(((run.spec.get(kind) or {}).get(name)) or {})
        return out

    def _fill(self, run: Run, value: Any) -> Any:
        if isinstance(value, dict):
            return {k: self._fill(run, v) for k, v in value.items()}
        if isinstance(value, str):
            return (value.replace("{sha}", run.spec["sha"]).replace("{run_id}", str(run.run_id))
                    .replace("{run_attempt}", str(run.spec.get("attempt", 1))))
        return value

    def _runner(self, labels: list[str]) -> dict:
        text = " ".join(labels).lower()
        mac = any(k in text for k in ("mac", "glaeda", "signing", "m4"))
        hosted = any(re.fullmatch(r"(ubuntu|macos)-[\d.]+(-\w+)?", l) for l in labels)
        return {"os": "macOS" if mac else "Linux", "environment": "github-hosted" if hosted else "self-hosted",
                "temp": "/sim/tmp", "name": "sim"}

    def _run_steps(self, run: Run, name: str, job: dict, js: JobState, t: float) -> None:
        steps_ctx: dict[str, dict] = {}
        job_env: dict[str, Any] = {}
        failed = False
        status = {"success": lambda: not failed and not run.cancelled, "failure": lambda: failed,
                  "cancelled": lambda: run.cancelled}
        base = self.ctx(run, name)
        ev0 = self.evaluator(run, base, status)
        runner = self._runner(self._labels(run, name, job, ev0))
        for scope in (self.wf.get("env") or {}, job.get("env") or {}):
            for k, v in scope.items():
                if k == "BASH_ENV":
                    continue
                try:
                    job_env[k] = expr.to_string(expr.render(v, self.evaluator(
                        run, self.ctx(run, name, steps_ctx, job_env, runner), status)))
                except expr.ExprError:
                    job_env[k] = ""
        step_over = {**self._override(run, "steps", "*"), **self._override(run, "steps", name)}
        used_names: set[str] = set()
        base_steps = (self.sc.get("baseline_steps") or {}).get(name, {})
        for idx, step in enumerate(job.get("steps") or []):
            sid = step.get("id") or f"__{idx}"
            sname = step.get("name") or step.get("uses") or step.get("run", "")[:40]
            c = self.ctx(run, name, steps_ctx, job_env, runner)
            ev = self.evaluator(run, c, status)
            record = {"index": idx, "id": step.get("id"), "name": sname, "outcome": "skipped", "exit": None}
            try:
                runs = expr.check_condition(step.get("if"), ev)
            except expr.ExprError as error:
                runs, record["error"] = False, f"if: {error}"
                failed = True
            if not runs:
                steps_ctx[sid] = {"outcome": "skipped", "conclusion": "skipped", "outputs": {}}
                js.steps.append(record)
                continue
            over = step_over.get(step.get("id") or "") or None
            if over is None and sname in step_over and (sname not in used_names or step_over[sname].get("all")):
                over = step_over[sname]
                used_names.add(sname)
            outputs = dict(self._fill(run, (base_steps.get(step.get("id") or "") or {}).get("outputs", {})))
            outcome, code, notes, env_add = "success", 0, [], {}
            run_text = step.get("run") or ""
            if over and over.get("outcome") == "skipped":
                steps_ctx[sid] = {"outcome": "skipped", "conclusion": "skipped", "outputs": {}}
                js.steps.append(record)
                continue
            if over and "outcome" in over:
                outcome = over["outcome"]
                code = over.get("exit", 1 if outcome == "failure" else 0)
                if outcome == "failure":
                    notes.append({"level": "error", "message": over.get("message",
                                  f"{sname}: Process completed with exit code {code} (scenario)")})
            else:
                missing = self.missing_script(run_text, run)
                if missing:
                    outcome, code = "failure", missing[1]
                    notes.append({"level": "error", "message": f"{sname}: {missing[0]}: No such file or directory; "
                                                               f"Process completed with exit code {code}"})
                elif name == "decide" and step.get("id") == "decide":
                    outcome, outputs, notes = self.drive_decide(run, step, ev)
                elif any(s in run_text for s in DRIVEN_SCRIPTS):
                    outcome, code, o, notes, env_add = self.drive_script(run, name, step, ev, job_env, runner, t)
                    outputs.update(o)
                elif step.get("id") == "gate" and name in PUBLISHERS:
                    outputs.update(self.model_gate(run, steps_ctx))
                    if outputs.get("refused") == "true":
                        notes.append({"level": "warning", "message": outputs.get("refusal_reason", "refused")})
                elif step.get("id") == "acquire" and name == "admit-nightly-next-source":
                    build = run.jobs["resolve-nightly-cmux-tui-client"].outputs.get("build_sha") or run.spec["sha"]
                    if self.world.feed_sha == build:
                        outputs["published"] = "true"
                        notes.append({"level": "notice", "message": f"{build[:9]} is already in the feed; nothing to "
                                                                    "build (modelled admission)"})
                elif step.get("id") == "recheck" and name in PUBLISHERS:
                    already = self.world.feed_sha and self.world.order(self.world.feed_sha) >= 0 and \
                        self.world.feed_sha == (steps_ctx.get("source", {}).get("outputs", {}).get("build_sha")
                                                or run.spec["sha"])
                    outputs["already_published"] = "true" if already else "false"
            if over:
                outputs.update(self._fill(run, over.get("outputs", {})))
                env_add.update(over.get("env", {}))
                if over.get("annotation"):
                    notes.append({"level": "warning", "message": over["annotation"]})
            if LEASE_SCRIPT in run_text and outcome == "success":
                js.ran_lease = True
            try:
                coe = expr.truthy(expr.render(step.get("continue-on-error", False), ev))
            except expr.ExprError:
                coe = False
            conclusion = "success" if outcome == "success" or coe else "failure"
            if conclusion == "failure":
                failed = True
            for n in notes:
                run.annotations.append({"job": name, "step": sname, **n})
            job_env.update(env_add)
            steps_ctx[sid] = {"outcome": outcome, "conclusion": conclusion, "outputs": outputs}
            record.update(outcome=outcome, conclusion=conclusion, exit=code)
            js.steps.append(record)
        js.result = "failure" if failed else "success"
        c = self.ctx(run, name, steps_ctx, job_env, runner)
        ev = self.evaluator(run, c, status)
        outs = {}
        for k, v in (job.get("outputs") or {}).items():
            try:
                outs[k] = expr.to_string(expr.render(v, ev))
            except expr.ExprError:
                outs[k] = ""
        js.outputs = outs
        if failed:
            bad = [s for s in js.steps if s.get("conclusion") == "failure"]
            if bad:
                js.why = f"step '{bad[0]['name']}' failed (exit {bad[0]['exit']})"

    def missing_script(self, text: str, run: Run | None = None) -> tuple[str, int] | None:
        missing = self.missing | set((run.spec.get("missing_files") or []) if run else [])
        for path, code, guarded in scripts_invoked(text):
            if guarded:
                continue
            rel = repo_path(path)
            if rel is None:
                continue
            if rel in missing or not (self.root / rel).exists():
                return path, code
        return None

    # --- drivers
    def _decide_env(self, run: Run, step: dict, ev) -> dict:
        env = {}
        for k, v in (step.get("env") or {}).items():
            try:
                env[k] = expr.to_string(expr.render(v, ev))
            except expr.ExprError:
                env[k] = ""
        env["JOB_END_EPOCH"] = str(int(__import__("time").time()) + 3000)
        env.setdefault("NIGHTLY_NEXT_FEED_BASE", "https://example.invalid/nightly-next")
        env.update(NO_NETWORK)
        return env

    def drive_decide(self, run: Run, step: dict, ev):
        import datetime as dt

        w = self.world
        track_tag = "nightly-next" if run.spec.get("ref", "").endswith("/nightly-next") else "nightly"
        refs, releases, dates = {}, {}, {}
        if w.tag_sha:
            refs[f"tags/{track_tag}"] = {"type": "commit", "sha": w.tag_sha}
            dates[w.tag_sha] = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=w.published_age_hours)
                                ).strftime("%Y-%m-%dT%H:%M:%SZ")
        if w.feed_sha:
            releases[track_tag] = f"notes\n<!-- cmux-published-sha: {w.feed_sha} -->\n"
        world = {
            "context": {"eventName": run.spec["event"], "ref": run.spec.get("ref", "refs/heads/nightly-next"),
                        "sha": run.spec["sha"], "runId": run.run_id,
                        "payload": {"schedule": run.spec["schedule"]} if run.spec.get("schedule") else {}},
            "env": self._decide_env(run, step, ev), "refs": refs, "releases": releases, "commit_dates": dates,
            "compare": self.sc.get("compare", {}),
            **({"decidePath": str(self.decide_path)} if self.decide_path is not None else {}),
        }
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as handle:
            json.dump(world, handle)
        try:
            proc = subprocess.run(["node", str(HERE / "decide_harness.cjs"), str(self.root), handle.name],
                                  capture_output=True, text=True, timeout=60)
        finally:
            os.unlink(handle.name)
        if proc.returncode != 0:
            return "failure", {}, [{"level": "error", "message": f"decide harness: {proc.stderr[-400:]}"}]
        out = json.loads(proc.stdout)
        run.calls += [f"decide: {c}" for c in out["calls"]]
        return ("failure" if out["failed"] else "success"), out["outputs"], out["annotations"]

    def drive_script(self, run: Run, name: str, step: dict, ev, job_env: dict, runner: dict, t: float):
        """Run the step's real shell with gh, curl and the signer tools stubbed."""
        work = Path(tempfile.mkdtemp(prefix="nightly-sim-"))
        try:
            world = self.api_view(t)
            (work / "world.json").write_text(json.dumps(world))
            for f in ("out", "env", "calls", "summary"):
                (work / f).write_text("")
            env = {"PATH": f"{HERE / 'stubs'}:{os.environ.get('PATH', '')}", "HOME": str(work),
                   "GITHUB_OUTPUT": str(work / "out"), "GITHUB_ENV": str(work / "env"),
                   "GITHUB_STEP_SUMMARY": str(work / "summary"), "NIGHTLY_SIM_WORLD": str(work / "world.json"),
                   "NIGHTLY_SIM_CALLS": str(work / "calls"), "RUNNER_TEMP": str(work), "GH_TOKEN": "sim",
                   "GITHUB_RUN_ID": str(run.run_id), "GITHUB_RUN_ATTEMPT": str(run.spec.get("attempt", 1)),
                   "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_WORKSPACE": str(self.root),
                   "GITHUB_SHA": run.spec["sha"], "RUNNER_OS": runner.get("os", "Linux"),
                   "PUBLISH_TOOLING": str(self.root / "scripts"), "NIGHTLY_NEXT_REMOTE": str(work / "no-remote"),
                   # The world is one snapshot per step: no minute passes inside it, so a step's own wait for another
                   # run (resolve-leave-build-slot.sh's same-commit owner) reads it once and ends at its bound.
                   "SAME_SHA_WAIT_MINUTES": "0", "SAME_SHA_POLL_SECONDS": "0",
                   **NO_NETWORK}
            if name == "nightly-next-one":
                env["IN_SLOT"] = "1"
                env.setdefault("BUILD_SHA", run.jobs["resolve-nightly-cmux-tui-client"].outputs.get("build_sha", ""))
            env.update({k: v for k, v in job_env.items() if isinstance(v, str)})
            env["PUBLISH_TOOLING"] = str(self.root / "scripts")  # the job's .publish-tooling checkout is this tree
            # The feed as it stands at minute t, as local files: nightly_version.read_feed reads a path as it reads
            # https, so the real appcast proof (nightly_next_same_sha.py) answers from the simulated feed.
            feed_dir = work / "feed"
            feed_dir.mkdir()
            feeds = env.get("NIGHTLY_FEEDS") or "appcast-arm64.xml"
            for feed in feeds.split():
                (feed_dir / feed).write_text(appcast(self.world.feed_sha, len(self.world.publishes) + 100))
            env["NIGHTLY_NEXT_FEED_BASE"] = str(feed_dir)
            env["NIGHTLY_FEEDS"] = feeds
            for k, v in (step.get("env") or {}).items():
                try:
                    env[k] = expr.to_string(expr.render(v, ev))
                except expr.ExprError:
                    env[k] = ""
            text = expr.render(step.get("run", ""), ev)
            text = text.replace(".publish-tooling/scripts/", "scripts/")
            began = __import__("time").monotonic()
            proc = subprocess.run(["bash", "-e", "-c", text], cwd=self.root, env=env, capture_output=True,
                                  text=True, timeout=120)
            run.calls.append(f"{name}: step '{step.get('name')}' ran its real script in "
                             f"{__import__('time').monotonic() - began:.1f}s, exit {proc.returncode}")
            outputs = parse_kv((work / "out").read_text())
            env_add = parse_kv((work / "env").read_text())
            notes = []
            for line in (proc.stdout + "\n" + proc.stderr).splitlines():
                m = _ANNOTATION_RE.match(line) if line.startswith("::") else None
                if m:
                    notes.append({"level": m.group(1), "message": m.group(2)})
            run.calls += [f"{name}: {c}" for c in (work / "calls").read_text().splitlines()]
            outcome = "success" if proc.returncode == 0 else "failure"
            if outcome == "failure":
                notes.append({"level": "error", "message": f"exit {proc.returncode}: {proc.stderr.strip()[-300:]}"})
            return outcome, proc.returncode, outputs, notes, env_add
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def api_view(self, t: float) -> dict:
        """What the GitHub API shows at minute t: the branch refs, and each run with its jobs and their steps."""
        repo = "repos/manaflow-ai/cmux"
        api: dict[str, Any] = {}
        for r in ("heads/nightly-next", "heads/feat-cmux-next", "heads/main"):
            sha = self.world.ref_at(r, t)
            if sha:
                api[f"{repo}/git/ref/{r}"] = {"ref": f"refs/{r}", "object": {"sha": sha, "type": "commit"}}
        runs_by_sha: dict[str, list] = {}
        run_list = []
        for run in self.runs:
            if run.arrival > t:
                continue
            created = iso(run.arrival)
            info = {"id": run.run_id, "head_sha": run.spec["sha"], "head_branch": run.spec.get("ref", "").rsplit("/", 1)[-1],
                    "status": "completed" if run.state == "done" else "in_progress", "created_at": created,
                    "run_started_at": iso(run.started if run.started is not None else run.arrival),
                    "html_url": f"https://github.com/manaflow-ai/cmux/actions/runs/{run.run_id}"}
            api[f"{repo}/actions/runs/{run.run_id}"] = info
            jobs = []
            for name, js in run.jobs.items():
                if js.state in ("new",):
                    continue
                started = js.start is not None and js.start <= t
                done = js.state == "done" and js.end is not None and js.end <= t
                steps = []
                for s in js.steps:
                    concl = s.get("conclusion") or ("skipped" if s["outcome"] == "skipped" else s["outcome"])
                    steps.append({"name": s["name"], "status": "completed" if done else "in_progress",
                                  "conclusion": concl if done else None})
                if started and not done:
                    # Mid-job: the steps up to the leave step are complete, the one after it is running.
                    names = [s["name"] for s in steps]
                    cut = names.index("Leave the push slot to a newer nightly-next push") + 1 \
                        if "Leave the push slot to a newer nightly-next push" in names else 0
                    for i, s in enumerate(steps):
                        if i < cut:
                            s["status"], s["conclusion"] = "completed", js.steps[i].get("conclusion") or "skipped"
                        elif i == cut:
                            s["status"] = "in_progress"
                    steps = steps[:cut + 1]
                job_created = max([run.jobs[n].end or 0 for n in self.needs[name] if n in run.jobs] + [run.arrival])
                jobs.append({"name": name, "status": "completed" if done else ("in_progress" if started else "queued"),
                             "conclusion": (js.result if done else None), "created_at": iso(job_created),
                             "started_at": iso(js.start) if started else None,
                             "completed_at": iso(js.end) if done else None, "steps": steps})
            page = {"total_count": len(jobs), "jobs": jobs}
            api[f"{repo}/actions/runs/{run.run_id}/jobs"] = page
            api[f"{repo}/actions/runs/{run.run_id}/attempts/{run.spec.get('attempt', 1)}/jobs"] = page
            runs_by_sha.setdefault(run.spec["sha"], []).append(info)
            run_list.append({"headSha": run.spec["sha"], "url": info["html_url"], "databaseId": run.run_id,
                             "status": info["status"]})
        api[f"{repo}/actions/workflows/nightly.yml/runs"] = {"workflow_runs": [i for v in runs_by_sha.values() for i in v]}
        return {"api": api, "run_list": list(reversed(run_list))}

    def model_gate(self, run: Run, steps_ctx: dict) -> dict:
        sha = steps_ctx.get("source", {}).get("outputs", {}).get("build_sha") or run.spec["sha"]
        feed = self.world.feed_sha
        if feed and self.world.order(feed) > self.world.order(sha) >= 0:
            return {"refused": "true", "refusal_reason": f"the feed already has {feed[:9]}, newer than {sha[:9]} "
                                                         "(modelled gate)"}
        return {"refused": "false", "refusal_reason": ""}

    # --- explanations
    def explain_false(self, run: Run, name: str) -> str:
        text = expr.condition_text(self.jobs[name].get("if"))
        ev = self.evaluator(run, self.ctx(run, name), self._job_status(run, name))
        if text is None:
            bad = [a for a in self.needs[name] if run.jobs[a].result != "success"]
            return "success() is false: " + ", ".join(f"{a} {run.jobs[a].result}" for a in bad)
        node = expr.parse(text)
        parts = []

        def conj(n):
            if n[0] == "and":
                conj(n[1])
                conj(n[2])
            else:
                parts.append(n)
        conj(node)
        if not expr.uses_status_function(text) and not ev.status["success"]():
            bad = [a for a in self.ancestors[name] if run.jobs[a].result != "success"]
            return "implicit success() is false: " + ", ".join(sorted(f"{a} {run.jobs[a].result}" for a in bad))
        false = []
        for p in parts:
            try:
                if not expr.truthy(ev._eval(p)):
                    false.append(unparse(p, ev))
            except expr.ExprError:
                pass
        return "false: " + "; ".join(false[:4]) if false else "if: false"

    # --- report
    def report(self) -> dict:
        runs = []
        for run in self.runs:
            jobs = {}
            for n, js in run.jobs.items():
                state = js.result if js.state == "done" else js.state
                jobs[n] = {"state": state, "why": js.why}
            pub = [p for p in self.world.publishes if p["run"] == run.rid]
            conclusion = ("in_progress" if any(j.state != "done" for j in run.jobs.values()) else
                          "failure" if any(j.result == "failure" for j in run.jobs.values()) else
                          "cancelled" if run.cancelled or any(j.result == "cancelled" for j in run.jobs.values())
                          else "success")
            entry = {"id": run.rid, "event": run.spec["event"], "sha": run.spec["sha"][:9], "group": run.group,
                     "conclusion": conclusion, "published": bool(pub), "cancel_reason": run.cancel_reason,
                     "jobs": jobs, "annotations": run.annotations, "calls": run.calls}
            entry["why_no_publish"] = [] if pub else self.why_no_publish(run)
            runs.append(entry)
        result = {"scenario": self.sc["name"], "runs": runs, "publishes": self.world.publishes,
                  "feed_sha": self.world.feed_sha,
                  "end_time": getattr(self, "end_time", None),
                  "stop_reason": getattr(self, "stop_reason", "not_started")}
        result["violations"] = invariants(result, self)
        return result

    def why_no_publish(self, run: Run) -> list[str]:
        out = []
        if run.cancelled:
            out.append(run.cancel_reason)
        d = run.jobs.get("decide")
        if d and d.result == "success":
            o = d.outputs
            out.append(f"decide: should_build={o.get('should_build')} should_publish={o.get('should_publish')} "
                       f"one_job={o.get('one_job')} no_publish={o.get('no_publish')}")
        one_job = (d.outputs.get("one_job") == "true") if d else False
        for p in (("nightly-next-one",) if one_job else ("publish-nightly",)):
            js = run.jobs.get(p)
            if not js:
                continue
            state = js.result if js.state == "done" else js.state
            line = f"{p}: {state}"
            if js.why:
                line += f" ({js.why})"
            if state == "success" and not published(js):
                o = js.outputs
                line += (f" ran but did not publish: left={o.get('left')} refused={o.get('refused')} "
                         f"feed_written={o.get('feed_written')} already_published={o.get('already_published')}")
            out.append(line)
        for n, js in run.jobs.items():
            if js.state == "waiting":
                out.append(f"{n}: {js.why}")
        return out


class _Secrets(dict):
    def __init__(self, missing):
        super().__init__()
        self.missing = set(missing)

    def __contains__(self, key):
        return True

    def __getitem__(self, key):
        return "" if key in self.missing else "***"

    def get(self, key, default=None):
        return self[key]

    def __iter__(self):
        return iter(())


def unparse(node, ev) -> str:
    """Short text of a sub-expression with its value."""
    def txt(n):
        tag = n[0]
        if tag == "lit":
            return repr(n[1]) if isinstance(n[1], str) else expr.to_string(n[1])
        if tag == "ctx":
            return n[1]
        if tag == "prop":
            return f"{txt(n[1])}.{n[2]}"
        if tag == "index":
            return f"{txt(n[1])}[{txt(n[2])}]"
        if tag == "star":
            return f"{txt(n[1])}.*"
        if tag == "not":
            return f"!{txt(n[1])}"
        if tag in ("and", "or"):
            return f"({txt(n[1])} {'&&' if tag == 'and' else '||'} {txt(n[2])})"
        if tag == "cmp":
            return f"{txt(n[2])} {n[1]} {txt(n[3])}"
        if tag == "call":
            return f"{n[1]}({', '.join(txt(a) for a in n[2])})"
        return "?"
    shown = txt(node)
    if node[0] == "cmp":
        try:
            left = expr.to_string(ev._eval(node[2]))
            return f"{shown} (is {left!r})"
        except expr.ExprError:
            pass
    return shown[:200]


def appcast(sha: str, build: int) -> str:
    item = (f'<item><title>{build}</title><sparkle:version>{build}</sparkle:version>'
            f'<cmux:sourceCommit>{sha}</cmux:sourceCommit></item>') if sha else ""
    return ('<?xml version="1.0"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
            f'xmlns:cmux="https://cmux.com/xml-namespaces/cmux"><channel>{item}</channel></rss>\n')


def iso(minute: float | None) -> str | None:
    import datetime as dt

    if minute is None:
        return None
    base = dt.datetime(2026, 1, 1, tzinfo=dt.timezone.utc)
    return (base + dt.timedelta(minutes=minute)).strftime("%Y-%m-%dT%H:%M:%SZ")


def published(js: JobState) -> bool:
    o = js.outputs
    if js.result != "success" or o.get("left") == "true" or o.get("refused") == "true":
        return False
    if o.get("already_published") == "true":
        return False
    if js.name == "nightly-next-one":
        return o.get("feed_written") == "true"  # the nightly-next feed is the publication
    return o.get("feed_written") == "true" or o.get("tag_status") == "updated"


_ANNOTATION_RE = re.compile(r"::(notice|warning|error)[^:]*::(.*)")
_HEREDOC_RE = re.compile(r"([A-Za-z_][\w-]*)<<(\S+)$")
_SCRIPT_EXT_RE = re.compile(r"\.(?:sh|py|mjs|cjs|js)$")


def parse_kv(text: str) -> dict:
    out = {}
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        m = _HEREDOC_RE.match(line) if "<<" in line else None
        if m:
            end = lines.index(m.group(2), i + 1) if m.group(2) in lines[i + 1:] else len(lines)
            out[m.group(1)] = "\n".join(lines[i + 1:end])
            i = end + 1
            continue
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
        i += 1
    return out


_INVOKE = re.compile(
    r"(?:^|[;&|(]\s*|\bthen\s+|\belse\s+|\bdo\s+|&&\s*|\|\|\s*)"
    r"(?:[A-Z_]+=\S*\s+)*(?:(bash|sh|python3|node)(?:\s+-[A-Za-z]+)*\s+)?"
    r"(\"?(?:\$PUBLISH_TOOLING|\$\{PUBLISH_TOOLING\}|\$GITHUB_WORKSPACE|\$\{GITHUB_WORKSPACE\}|\.publish-tooling|"
    r"\.nightly-signing-control|\./scripts|scripts)/[\w./+-]+\"?)",
    re.M,
)


def _in_comment_or_quotes(line: str, pos: int) -> bool:
    """Whether index pos on a shell line is inside a # comment or quoted text (outside $(...) substitutions)."""
    in_single = False
    in_double = False
    # Each entry tracks (saved_in_double, nested_paren_depth) for an active $(...) substitution.
    subst_stack: list[list[int]] = []
    i = 0
    while i < pos:
        ch = line[i]
        if ch == "\\" and not in_single:
            i += 2
            continue
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "$" and not in_single and line[i : i + 2] == "$(":
            subst_stack.append([1 if in_double else 0, 0])
            in_double = False
            i += 2
            continue
        elif ch == "(" and not in_single and not in_double and subst_stack:
            subst_stack[-1][1] += 1
        elif ch == ")" and not in_single and not in_double and subst_stack:
            if subst_stack[-1][1] > 0:
                subst_stack[-1][1] -= 1
            else:
                in_double = bool(subst_stack.pop()[0])
        elif ch == "#" and not in_single and not in_double:
            if i == 0 or line[i - 1] in " \t;&|(":
                return True
        i += 1
    return in_single or in_double


def scripts_invoked(text: str):
    """(path, exit code when missing, guarded) for each script a run: block starts. A shell comment line
    starts nothing (a `# ... scripts/x.sh makes one` note is prose)."""
    if (
        "scripts/" not in text
        and "PUBLISH_TOOLING" not in text
        and "GITHUB_WORKSPACE" not in text
        and ".publish-tooling/" not in text
        and ".nightly-signing-control/" not in text
    ):
        return
    text = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    for m in _INVOKE.finditer(text):
        line_start = text.rfind("\n", 0, m.start(2)) + 1
        line_end = text.find("\n", m.start(2))
        line = text[line_start:] if line_end == -1 else text[line_start:line_end]
        if _in_comment_or_quotes(line, m.start(2) - line_start):
            continue
        interp, path = m.group(1), m.group(2).strip('"')
        if not interp and not path.startswith("./") and not path.startswith("$"):
            # `scripts/x.sh` at command position runs it; anything else (an argument) is not a start.
            pass
        if path.endswith("/") or "*" in path:
            continue
        code = 2 if interp == "python3" else 127
        if interp is None and not _SCRIPT_EXT_RE.search(path):
            continue
        rel = repo_path(path)
        guarded = bool(rel) and (f"-f {path}" in text or f'-f "{path}"' in text or "[ -f \"$s\" ]" in text
                                 or "[ -f $f ]" in text or f"-f {rel}" in text or "hashFiles" in text)
        yield path, code, guarded


def repo_path(path: str) -> str | None:
    p = path
    for prefix, repl in (("$PUBLISH_TOOLING/", "scripts/"), ("${PUBLISH_TOOLING}/", "scripts/"),
                         ("$GITHUB_WORKSPACE/", ""), ("${GITHUB_WORKSPACE}/", ""),
                         (".publish-tooling/", ""), (".nightly-signing-control/", ""), ("./", "")):
        if p.startswith(prefix):
            p = repl + p[len(prefix):]
    if "$" in p or not p.startswith("scripts/"):
        return None
    return p


def invariants(result: dict, sim: Sim) -> list[dict]:
    out = []
    for r in result["runs"]:
        if r["conclusion"] == "success" and not r["published"]:
            run = next(x for x in sim.runs if x.rid == r["id"])
            decide = run.jobs.get("decide")
            building = bool(decide) and decide.outputs.get("should_build") == "true"
            publishing = bool(decide) and decide.outputs.get("should_publish") == "true"
            publisher = run.jobs.get("nightly-next-one" if decide and
                                     decide.outputs.get("one_job") == "true" else "publish-nightly")
            # A publisher that ran successfully needs an actual publication or an explicit skip
            # outcome. An unrelated notice (e.g. a cache miss) is never evidence of either.
            unexplained_publisher = (publishing and publisher and publisher.result == "success"
                                     and not any(publisher.outputs.get(k) == "true"
                                                 for k in ("left", "refused", "already_published")))
            # decide's own notice explains a skip only when decide skipped; "needs an app build" is no reason.
            reasons = [a for a in r["annotations"] if not (a.get("job") == "decide" and building)]
            if unexplained_publisher or not reasons:
                out.append({"rule": "silent-success", "run": r["id"],
                            "message": f"run {r['id']} concluded success, published nothing and "
                                       + ("its publisher has no explicit skip outcome" if unexplained_publisher
                                          else "shows no reason on its page")})
    pubs = sorted(result["publishes"], key=lambda p: p["start"])
    for i, a in enumerate(pubs):
        for b in pubs[i + 1:]:
            overlap = a["end"] > b["start"]
            same_group = bool(a["group"]) and a["group"] == b["group"]
            if overlap and not same_group and not (a["lease"] and b["lease"]):
                out.append({"rule": "racing-publish", "run": b["run"],
                            "message": f"{a['run']} and {b['run']} publish at once in different groups "
                                       f"({a['group']!r}, {b['group']!r}) and not both under the publish lease"})
            if a["sha"] == b["sha"]:
                out.append({"rule": "duplicate-publish", "run": b["run"],
                            "message": f"{a['run']} and {b['run']} both publish {a['sha'][:9]}"})
    for p in result["publishes"]:
        if p["feed_before"] and sim.world.order(p["feed_before"]) > sim.world.order(p["sha"]) >= 0:
            out.append({"rule": "feed-backwards", "run": p["run"],
                        "message": f"{p['run']} published {p['sha'][:9]} over the newer {p['feed_before'][:9]}"})
    return out


def check_expect(result: dict, expect: dict) -> list[str]:
    errs = []
    want_v = sorted(expect.get("violations", []))
    got_v = sorted({v["rule"] for v in result["violations"]})
    if want_v != got_v:
        errs.append(f"violations: expected {want_v}, got {got_v}: " +
                    "; ".join(v["message"] for v in result["violations"]))
    by = {r["id"]: r for r in result["runs"]}
    for rid, exp in (expect.get("runs") or {}).items():
        r = by.get(rid)
        if not r:
            errs.append(f"no run {rid}")
            continue
        for key in ("conclusion", "published"):
            if key in exp and r[key] != exp[key]:
                errs.append(f"{rid}.{key}: expected {exp[key]!r}, got {r[key]!r} (why: {r['why_no_publish']})")
        for job, state in (exp.get("jobs") or {}).items():
            got = r["jobs"].get(job, {}).get("state")
            if got != state:
                errs.append(f"{rid}.{job}: expected {state}, got {got} ({r['jobs'].get(job, {}).get('why')})")
        text = json.dumps(r["why_no_publish"]) + json.dumps(r["annotations"])
        for needle in exp.get("why_contains", []):
            if needle not in text:
                errs.append(f"{rid}: no {needle!r} in why/annotations: {r['why_no_publish']}")
    return errs


def render_text(result: dict, verbose: bool = False) -> str:
    lines = [f"== {result['scenario']}"]
    for r in result["runs"]:
        lines.append(f"run {r['id']} {r['event']} {r['sha']} -> {r['conclusion']}, "
                     f"{'PUBLISHED' if r['published'] else 'no publish'}  [group {r['group']}]")
        ran = [n for n, j in r["jobs"].items() if j["state"] not in ("skipped",)]
        ran_text = ", ".join(f"{n}={r['jobs'][n]['state']}" for n in ran)
        lines.append(f"  ran/other: {ran_text}")
        if verbose:
            for n, j in r["jobs"].items():
                if j["state"] == "skipped":
                    lines.append(f"  skip {n}: {j['why'][:220]}")
        for w in r["why_no_publish"]:
            lines.append(f"  why: {w[:400]}")
        for a in r["annotations"][:8]:
            lines.append(f"  {a['level']}: [{a.get('job')}] {a['message'][:240]}")
    for v in result["violations"]:
        lines.append(f"VIOLATION {v['rule']}: {v['message']}")
    return "\n".join(lines)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("scenarios", nargs="*", help="scenario files (default: every scenarios/*.json)")
    ap.add_argument("--workflow", type=Path, default=DEFAULT_WORKFLOW)
    ap.add_argument("--root", type=Path, default=REPO, help="tree whose scripts the steps run (default: this repo)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("--no-expect", action="store_true", help="report only; do not check the scenario's expect")
    args = ap.parse_args(argv)
    if args.scenarios:
        paths = [Path(p) for p in args.scenarios]
    else:
        names: list[str] = []
        with os.scandir(SCENARIOS) as it:
            for entry in it:
                n = entry.name
                if n.endswith(".json") and not n.startswith("_"):
                    names.append(n)
        names.sort()
        paths = [SCENARIOS / n for n in names]
    failures = 0
    all_results = []

    def run_one(path):
        sc = load_scenario(path)
        workflow = Path(sc["workflow"]) if sc.get("workflow") else args.workflow
        if sc.get("workflow") and not workflow.is_absolute():
            workflow = path.parent / workflow
        wf = load_yaml(workflow)
        sim = Sim(wf, sc, args.root.resolve())
        sim.simulate()
        result = sim.report()
        errs = [] if args.no_expect else check_expect(result, sc.get("expect", {}))
        result["expect_errors"] = errs
        return result, errs

    # Scenarios are independent and nearly all subprocess time (node decide harness, bash step scripts): run them
    # side by side, print in file order. Serial, ten scenarios took 5+ minutes and hit the CI step bound.
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor(max_workers=min(len(paths), os.cpu_count() or 2, 8) or 1) as pool:
        outcomes = list(pool.map(run_one, paths))
    for result, errs in outcomes:
        all_results.append(result)
        if not args.json:
            print(render_text(result, args.verbose))
            for e in errs:
                print(f"EXPECT FAILED: {e}")
            print(f"-- {'ok' if not errs else 'FAIL'}\n")
        failures += bool(errs)
    if args.json:
        print(json.dumps(all_results, indent=1))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
