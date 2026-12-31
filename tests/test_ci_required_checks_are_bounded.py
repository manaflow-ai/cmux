#!/usr/bin/env python3
"""A required check must be bounded, and a superseded PR run must be cancelled.

Two properties, both of which CI is structurally unable to complain about
because neither one makes anything fail.

A job with no `timeout-minutes` inherits GitHub's six-hour default. Every job
in `ci.yml` declares one between 5 and 20 minutes except `ci-status`, which is
the required aggregate: the check every pull request in the repository is
blocked on. A hang there blocks the whole repository for six hours and reads
as "still running" the entire time.

A `pull_request` workflow with no concurrency group starts a fresh run per
push and lets the superseded ones finish. `ci.yml` and most of its neighbours
already cancel; five path-filtered workflows had no group at all.

Both rules stay derived rather than listed. The required contexts come from
the repository ruleset and are matched to jobs by name, and a context that
stops matching any job fails this test rather than quietly guarding nothing.
"""

from __future__ import annotations

import importlib.util
import re
import sys
from pathlib import Path

import yaml

# libyaml's C loader parses these workflows about 13x faster than the pure
# Python SafeLoader; the Linux reading-changes shards ran out of CPU on it.
_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load(text):
    return yaml.load(text, Loader=_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"

# The required contexts of the branch this tree targets (required checks are per branch), from the one in-tree
# mirror of the rulesets. scripts/ci/required_status_checks.py reconciles main's against GitHub.
# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import required_status_checks as _required_status_checks  # noqa: E402
# A hung job wastes runners whether or not its check is required.
ALWAYS_BOUNDED = ("ci-status", "web-validation")
# pull_request workflows that end a superseded run themselves instead of with a
# concurrency group, and why a group would be wrong there.
OWN_SUPERSESSION = {
    # Its pull_request and push runs only debounce: each waits for quiet (at
    # most a few minutes) and exits 0 once it sees a newer event's run
    # (next_batch.py `superseded`), within its 15-minute timeout. Cancelling one
    # instead would read as a red run on the pull request.
    "cmux-next-batch.yml": "debounce runs supersede themselves and exit 0",
    # Its seconds-long `changed` gate has no group on purpose: it diffs against the previous head, and a push that
    # measures nothing must not cancel the head still being measured. The measuring `report` job cancels per pull
    # request through its own job-level concurrency.
    "chat-open-perf-report.yml": "the changed gate has no group; the report job cancels per pull request",
    # A ~10 s check per event. Its group with cancel-in-progress left cancelled check runs on the head that the
    # bot-approve gate and the land queue read as red (#76115, #76273); without cancel-in-progress a group still
    # cancels a pending run. Each run reads its own event's title and body, and the newest run of a name decides.
    "private-names.yml": "a cancelled run reads as red; each ~10 s run reads its own event and the newest decides",
}
# Every context whose workflows must be bounded. Tests patch this name.
REQUIRED_CONTEXTS = tuple(dict.fromkeys((*_required_status_checks.required_checks_for(ROOT), *ALWAYS_BOUNDED)))


# A job whose `if` is `github.event_name == 'workflow_dispatch' && ...` (no top-level ||) never runs on a pull
# request, so it leaves no superseded pull request run; its group is keyed by its dispatch inputs (cmux#63833
# verify-fleet keys on inputs.pr), which a pull request context cannot evaluate.
DISPATCH_ONLY = re.compile(r"^\$\{\{\s*github\.event_name == 'workflow_dispatch' && ")


def pull_request_jobs(workflow: dict) -> dict:
    def dispatch_only(job) -> bool:
        cond = " ".join(str((job or {}).get("if") or "").split())
        return bool(DISPATCH_ONLY.match(cond)) and "||" not in _top_level(cond)
    jobs = {job_id: job for job_id, job in (workflow.get("jobs") or {}).items() if not dispatch_only(job)}
    return {**workflow, "jobs": jobs}


def _top_level(cond: str) -> str:
    """COND with every parenthesized and quoted part removed."""
    out, depth, quoted = [], 0, False
    for char in cond.strip()[3:-2] if cond.strip().startswith("${{") else cond:
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
        elif not quoted and depth == 0:
            out.append(char)
    return "".join(out)


def load(path: Path) -> dict:
    parsed = _safe_load(path.read_text(encoding="utf-8"))
    return parsed if isinstance(parsed, dict) else {}


def triggers(workflow: dict) -> set[str]:
    # PyYAML resolves a bare `on:` key to the boolean True.
    on = workflow.get("on", workflow.get(True, {}))
    if isinstance(on, dict):
        return set(on)
    if isinstance(on, str):
        return {on}
    return set(on or ())



def reachable(roots: set[Path], workflows: dict[Path, dict]) -> set[Path]:
    """Required-check workflows plus the local reusable ones they call.

    ci.yml delegates whole areas through `uses: ./.github/workflows/...`.
    Those jobs run under ci.yml's run and gate ci-status exactly like its own
    jobs do, so a bound is worth just as much there. They are easy to miss
    because a reusable workflow has no runs of its own to look at.
    """
    seen: set[Path] = set()
    queue = list(roots)
    while queue:
        path = queue.pop()
        if path in seen or path not in workflows:
            continue
        seen.add(path)
        for job in (workflows[path].get("jobs") or {}).values():
            if not isinstance(job, dict):
                continue
            uses = job.get("uses", "")
            if isinstance(uses, str) and uses.startswith("./.github/workflows/"):
                queue.append(ROOT / uses.removeprefix("./"))
    return seen


def context_of(job_id: str, job: dict, path: Path, workflow: dict) -> str:
    name = job.get("name") or job_id
    if isinstance(name, str) and "${{" in name:
        # A name that differs only on a title or body edit (pattern pr-edit-fans-out-ci) is the check's
        # name on a push. Unknown expressions stay unmatched rather than silently drop coverage.
        from test_ci_pr_runs_cancel_superseded import ExpressionError, pr_context, resolve

        try:
            for event in ("pull_request_target", "pull_request"):
                if event in (workflow.get("on", workflow.get(True)) or {}):
                    return str(resolve(name, pr_context(workflow, event, 101, 1)))
        except (ExpressionError, KeyError, IndexError, TypeError, ValueError):
            return name
    return name


def main() -> int:
    workflows = {p: load(p) for p in sorted(WORKFLOWS.glob("*.y*ml"))}
    failures: list[str] = []

    # Which workflows own a required check, by what their jobs are called.
    owners: dict[str, set[Path]] = {}
    for path, workflow in workflows.items():
        for job_id, job in (workflow.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            try:
                context = context_of(job_id, job, path, workflow)
            except ValueError as error:
                failures.append(f"{path.name}:{job_id}: {error}")
                continue
            if context in REQUIRED_CONTEXTS:
                owners.setdefault(context, set()).add(path)

    unmatched = [c for c in REQUIRED_CONTEXTS if c not in owners]
    if unmatched:
        failures.append(
            "required contexts match no job; the ruleset and this list have "
            f"drifted apart: {', '.join(unmatched)}"
        )

    required_workflows = {path for paths in owners.values() for path in paths}
    for path in sorted(reachable(required_workflows, workflows)):
        for job_id, job in (workflows[path].get("jobs") or {}).items():
            if not isinstance(job, dict) or "uses" in job:
                continue
            if "timeout-minutes" not in job:
                failures.append(
                    f"{path.relative_to(ROOT)}:{job_id} has no "
                    "timeout-minutes, so it inherits GitHub's six-hour "
                    "default -- in a workflow that owns a required or always-bounded check"
                )

    for path, workflow in workflows.items():
        if "pull_request" not in triggers(workflow):
            continue
        # Job-level groups also bound superseded work. Validate every job, including
        # the explicitly preserved short gate, rather than exempt the whole workflow.
        from test_ci_pr_runs_cancel_superseded import job_groups_problem

        if not workflow.get("concurrency") and job_groups_problem(
                pull_request_jobs(workflow), path.name, "pull_request") is None:
            continue
        if not workflow.get("concurrency") and path.name not in OWN_SUPERSESSION:
            failures.append(
                f"{path.relative_to(ROOT)} runs on pull_request with no "
                "concurrency group, so every push leaves the superseded run "
                "running"
            )

    for name, reason in sorted(OWN_SUPERSESSION.items()):
        workflow = workflows.get(WORKFLOWS / name)
        if workflow is None or not reason.strip():
            failures.append(f"OWN_SUPERSESSION names {name}, which no longer exists or has no reason")
        elif "pull_request" not in triggers(workflow):
            failures.append(f"{name} no longer needs its OWN_SUPERSESSION entry; remove it")
        elif workflow.get("concurrency"):
            # A group here is the bug the entry records, not a reason to drop the entry (#81756 re-added
            # private-names' group and cancelled its check on 15 open pull requests).
            failures.append(f"{name} has a run-level concurrency group again, which OWN_SUPERSESSION says it must "
                            f"not have: {reason}")

    if failures:
        print("unbounded CI:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1

    print(
        f"{len(REQUIRED_CONTEXTS)} required and always-bounded checks are bounded; "
        "every pull_request workflow bounds superseded work"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
