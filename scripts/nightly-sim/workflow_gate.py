#!/usr/bin/env python3
"""Fast structural gate for the expensive CI workflow graphs.

The gate runs the existing nightly simulator with ``--workflow`` for every declared
trigger, then applies the simulator's structural lint and checks that jobs do not
silently share a lock or directory while they can run together.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import lint  # noqa: E402
import sim  # noqa: E402

_ORIG_SUBPROCESS_RUN = subprocess.run

# The workflows named in the CI cost review. A missing workflow is reported only by
# the caller that explicitly names it. The default set follows the current cmux tree.
DEFAULT_WORKFLOWS = (
    ".github/workflows/cmux-next.yml",
    ".github/workflows/ci.yml",
    ".github/workflows/cmux-tui-artifacts.yml",
    ".github/workflows/private-names.yml",
    ".github/workflows/pr-checks.yml",
    ".github/workflows/pr-router.yml",
)

# Literal resources are safe to compare. Values containing run or matrix identity
# are per-job resources and are intentionally ignored.
_RESOURCE = re.compile(
    r"(?<![A-Za-z0-9_])(?:"
    r"(?:/tmp|/var/tmp)/[A-Za-z0-9_.-]+"
    # GITHUB_WORKSPACE and RUNNER_TEMP are isolated per runner job. A fixed
    # absolute path is the cross-job collision that this check can prove.
    r"|[A-Za-z0-9_.-]+\.(?:lock|lck)"
    r")"
)
_DYNAMIC = re.compile(r"(?:GITHUB_RUN_ID|GITHUB_RUN_NUMBER|RUN_ID|RUN_ATTEMPT|matrix\.|strategy\.|github\.run_id)")


def workflow_events(wf: dict[str, Any]) -> list[str]:
    """Return every trigger key, handling PyYAML's YAML 1.1 ``on`` boolean."""
    on = wf.get("on", wf.get(True)) or {}
    if isinstance(on, list):
        return [str(event) for event in on]
    if isinstance(on, dict):
        return [str(event) for event in on]
    return []


def _jobs(wf: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {name: job for name, job in (wf.get("jobs") or {}).items() if isinstance(job, dict)}


def route_findings(wf: dict[str, Any]) -> list[dict[str, str]]:
    """Find events for which the workflow has no statically reachable job route."""
    findings: list[dict[str, str]] = []
    jobs = _jobs(wf)
    for event in workflow_events(wf):
        candidates = []
        for name, job in jobs.items():
            condition = job.get("if")
            # A literal false route is never reachable. Expressions are runtime
            # dependent and therefore count as a route for this fast check.
            if isinstance(condition, bool) and not condition:
                continue
            if isinstance(condition, str) and condition.strip().lower() in {"false", "${{ false }}"}:
                continue
            candidates.append(name)
        if jobs and not candidates:
            findings.append({"rule": "event-route-missing", "job": "", "message":
                             f"event {event!r} has no reachable job route"})
    if workflow_events(wf) and not jobs:
        findings.append({"rule": "event-route-missing", "job": "", "message": "workflow declares events but no jobs"})
    return findings


def _resource_uses(job: dict[str, Any]) -> set[str]:
    uses: set[str] = set()
    for step in job.get("steps") or []:
        if not isinstance(step, dict):
            continue
        text = str(step.get("run") or "")
        for resource in _RESOURCE.findall(text):
            # mktemp templates (XXXXXXXX) create a fresh directory per job.
            # Git creates one workspace-local index.lock per runner, so it is
            # not shared between jobs and is excluded from this cross-job check.
            if (resource != "index.lock" and not _DYNAMIC.search(resource)
                    and "${{" not in resource and "XXXXXXXX" not in resource):
                uses.add(resource)
    return uses


def _group(job: dict[str, Any]) -> str:
    value = job.get("concurrency")
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        return str(value.get("group") or "")
    return ""


def _ordered(a: str, b: str, needs: dict[str, list[str]]) -> bool:
    """Whether a job is an ancestor of the other and cannot overlap."""
    stack = list(needs.get(a, []))
    seen: set[str] = set()
    while stack:
        name = stack.pop()
        if name == b:
            return True
        if name in seen:
            continue
        seen.add(name)
        stack.extend(needs.get(name, []))
    return False


def shared_resource_findings(wf: dict[str, Any]) -> list[dict[str, str]]:
    """Reject literal lock/directory reuse between jobs that may run concurrently."""
    jobs = _jobs(wf)
    needs = {name: sim.Sim._needs_of(job) for name, job in jobs.items()}
    by_resource: dict[str, list[str]] = defaultdict(list)
    for name, job in jobs.items():
        for resource in _resource_uses(job):
            by_resource[resource].append(name)
    findings: list[dict[str, str]] = []
    for resource, names in by_resource.items():
        for i, left in enumerate(names):
            for right in names[i + 1:]:
                if _ordered(left, right, needs) or _ordered(right, left, needs):
                    continue
                left_group, right_group = _group(jobs[left]), _group(jobs[right])
                if left_group and left_group == right_group:
                    continue
                findings.append({"rule": "shared-lock-or-dir", "job": left,
                                 "message": f"{left} and {right} may run concurrently while sharing {resource!r}; "
                                            "give each job a unique path, dependency, or concurrency group"})
    return findings


def _scenario_data(events: list[str], name: str = "workflow-gate") -> dict[str, Any]:
    runs = [{"id": f"event-{i}", "event": event, "sha": f"{i + 1:040d}", "at": i}
            for i, event in enumerate(events)]
    return {
        "name": name,
        "extends": None,
        "commits": [f"{i:040d}" for i in range(1, max(3, len(events) + 2))],
        "refs": {"heads/main": "1" * 40},
        "runs": runs,
        "expect": {},
    }


def _scenario(events: list[str], path: Path) -> None:
    path.write_text(json.dumps(_scenario_data(events)))


def run_simulation(workflow: Path, root: Path, events: list[str],
                   *, wf: dict[str, Any] | None = None) -> dict[str, Any] | None:
    """Exercise the existing simulator against this workflow's event routes."""
    if not events:
        return None
    if subprocess.run is _ORIG_SUBPROCESS_RUN:
        # In-process simulation: avoids spawning a fresh Python interpreter, temp file I/O,
        # and re-parsing the workflow YAML when subprocess.run is not monkeypatched.
        try:
            parsed_wf = wf if wf is not None else sim.load_yaml(workflow)
            simulator = sim.Sim(parsed_wf, _scenario_data(events, f"workflow-gate-{workflow.stem}"), root.resolve())
            simulator.simulate()
            simulator.report()
        except Exception as err:  # noqa: BLE001
            return {"rule": "simulation-failed", "job": "", "message":
                    f"sim.py --workflow {workflow}: {str(err).strip()[-500:]}"}
        return None
    with tempfile.NamedTemporaryFile(prefix="workflow-gate-", suffix=".json") as handle:
        scenario = Path(handle.name)
        _scenario(events, scenario)
        proc = subprocess.run([sys.executable, str(HERE / "sim.py"), "--workflow", str(workflow),
                               "--root", str(root), "--no-expect", "--json", str(scenario)],
                              cwd=root, capture_output=True, text=True, timeout=120)
    if proc.returncode:
        return {"rule": "simulation-failed", "job": "", "message":
                f"sim.py --workflow {workflow}: exit {proc.returncode}: "
                f"{(proc.stderr or proc.stdout).strip()[-500:]}"}
    return None


def check_workflow(workflow: Path, root: Path) -> list[dict[str, str]]:
    if not workflow.exists():
        return [{"rule": "workflow-missing", "job": "", "message": f"workflow does not exist: {workflow}"}]
    try:
        wf = sim.load_yaml(workflow)
    except Exception as error:  # YAML parse errors are a gate finding with context.
        return [{"rule": "workflow-parse", "job": "", "message": f"{workflow}: {error}"}]
    resolved_root = root.resolve()
    findings = lint.lint(wf, resolved_root, None)
    # lint the local reusable workflows exactly as lint.py does.
    for job_name, job in _jobs(wf).items():
        uses = job.get("uses")
        if isinstance(uses, str) and uses.startswith("./.github/workflows/"):
            called = resolved_root / uses[2:]
            if not called.exists():
                findings.append({"rule": "needs-missing", "job": job_name, "message": f"calls {uses}, not in the tree"})
            else:
                called_wf = sim.load_yaml(called)
                for finding in lint.lint(called_wf, resolved_root, None):
                    finding = dict(finding)
                    finding["job"] = f"{called.name}:{finding['job']}"
                    findings.append(finding)
    findings.extend(route_findings(wf))
    findings.extend(shared_resource_findings(wf))
    sim_finding = run_simulation(workflow, resolved_root, workflow_events(wf), wf=wf)
    if sim_finding:
        findings.append(sim_finding)
    return findings


def changed_workflows(root: Path, revision: str, candidates: tuple[str, ...] = DEFAULT_WORKFLOWS) -> list[str]:
    """Return named workflows changed between ``revision`` and the checked-out head."""
    proc = subprocess.run(
        ["git", "diff", "--name-only", "--diff-filter=ACDMRT", revision, "HEAD", "--", ".github/workflows"],
        cwd=root,
        capture_output=True,
        text=True,
        check=True,
    )
    changed = set(proc.stdout.splitlines())
    return [workflow for workflow in candidates if workflow in changed]


# The baseline is linted against the current checkout. Only diagnostics derived
# entirely from the workflow's own job and step edges can be compared safely.
LOCAL_BASELINE_RULES = frozenset({"needs-not-direct", "step-undefined"})


def is_local_graph_finding(finding: dict[str, str]) -> bool:
    return finding["rule"] in LOCAL_BASELINE_RULES and ":" not in finding["job"]


def base_findings(workflow: Path, root: Path, revision: str) -> list[dict[str, str]] | None:
    """Findings of ``workflow`` as it was at ``revision``, or None when it did not exist there.

    The changed-workflow gate fails on findings a change adds, not on ones its base
    already had: a pull request that edits one line of a big workflow must not go red
    for every older finding in it (cmux#80527: 27 base findings in cmux-next.yml).
    """
    try:
        rel = workflow.resolve().relative_to(root)
    except ValueError:
        return None
    proc = subprocess.run(["git", "show", f"{revision}:{rel.as_posix()}"], cwd=root,
                          capture_output=True, text=True)
    if proc.returncode:
        return None
    # Never replay a historical workflow against head's scripts or use that to
    # excuse a newly missing script, reusable workflow output, or failed scenario.
    try:
        wf = sim.load_yaml_text(proc.stdout)
    except Exception:
        return None
    if not isinstance(wf, dict) or not isinstance(wf.get("jobs"), dict):
        return None
    return [f for f in lint.lint(wf, root, None) if is_local_graph_finding(f)]


def new_findings(head: list[dict[str, str]], base: list[dict[str, str]]) -> list[dict[str, str]]:
    """Head findings minus base findings, counted as a multiset of (rule, job, message)."""
    remaining: dict[tuple[str, str, str], int] = defaultdict(int)
    for finding in base:
        remaining[(finding["rule"], finding["job"], finding["message"])] += 1
    out = []
    for finding in head:
        key = (finding["rule"], finding["job"], finding["message"])
        if remaining[key]:
            remaining[key] -= 1
        else:
            out.append(finding)
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=REPO)
    parser.add_argument("--workflow", action="append", type=Path, dest="workflows",
                        help="workflow to check, repeatable")
    parser.add_argument("--changed-since", metavar="REV",
                        help="check only the named workflows changed since REV")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    root = args.root.resolve()
    if args.workflows:
        workflow_names = [str(p) for p in args.workflows]
    else:
        workflow_names = list(DEFAULT_WORKFLOWS)
    if args.changed_since:
        workflow_names = changed_workflows(root, args.changed_since, tuple(workflow_names))
    workflows = [root / Path(p) if not Path(p).is_absolute() else Path(p)
                 for p in workflow_names]
    if not workflows:
        if not args.json:
            print("workflow-gate: no named expensive workflow changed")
        return 0
    report = {str(path): check_workflow(path, root) for path in workflows}
    preexisting: dict[str, int] = {}
    if args.changed_since:
        for path in workflows:
            if not any(is_local_graph_finding(f) for f in report[str(path)]):
                continue
            base = base_findings(path, root, args.changed_since)
            if base is not None:
                kept = new_findings(report[str(path)], base)
                preexisting[str(path)] = len(report[str(path)]) - len(kept)
                report[str(path)] = kept
    failures = sum(len(items) for items in report.values())
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        for path, findings in report.items():
            for finding in findings:
                print(f"{finding['rule']}: [{path}:{finding['job']}] {finding['message']}")
            note = (f" ({preexisting[path]} more already on {args.changed_since}, not counted)"
                    if preexisting.get(path) else "")
            print(f"workflow-gate: {len(findings)} {'new ' if args.changed_since else ''}finding(s) in {path}{note}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
