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
import sys
from collections.abc import Iterator
from pathlib import Path

import yaml

from test_web_complexity_trusted_workflow import REQUIRED_CHECK, validate_metadata_routing


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"

# The required contexts on main, from the one in-tree mirror of the ruleset.
# scripts/ci/required_status_checks.py reconciles that mirror against GitHub.
_SPEC = importlib.util.spec_from_file_location(
    "required_status_checks", ROOT / "scripts/ci/required_status_checks.py"
)
_required_status_checks = importlib.util.module_from_spec(_SPEC)
assert _SPEC.loader is not None
# Registered before execution: the module defines a dataclass.
sys.modules["required_status_checks"] = _required_status_checks
_SPEC.loader.exec_module(_required_status_checks)
# A hung job wastes runners whether or not its check is required.
ALWAYS_BOUNDED = ("ci-status", "web-validation", "Web complexity")
# Every context whose workflows must be bounded. Tests patch this name.
REQUIRED_CONTEXTS = tuple(dict.fromkeys((*_required_status_checks.REQUIRED_CHECKS, *ALWAYS_BOUNDED)))


def load(path: Path) -> dict:
    parsed = yaml.safe_load(path.read_text(encoding="utf-8"))
    return parsed if isinstance(parsed, dict) else {}


def triggers(workflow: dict) -> set[str]:
    # PyYAML resolves a bare `on:` key to the boolean True.
    on = workflow.get("on", workflow.get(True, {}))
    if isinstance(on, dict):
        return set(on)
    if isinstance(on, str):
        return {on}
    return set(on or ())


WorkflowJob = tuple[Path, str, dict]


def workflow_job_routes(
    path: Path, workflows: dict[Path, dict], callers: tuple[WorkflowJob, ...] = ()
) -> Iterator[tuple[WorkflowJob, ...]]:
    """Yield each runnable job with the chain of local reusable calls that reaches it."""
    local_prefix = "./.github/workflows/"
    for job_id, job in (workflows[path].get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        route = (*callers, (path, job_id, job))
        if "uses" not in job:
            yield route
            continue
        uses = job["uses"]
        if not isinstance(uses, str) or not uses.startswith(local_prefix):
            continue
        target = path.parent / uses.removeprefix(local_prefix)
        if target not in workflows or "workflow_call" not in triggers(workflows[target]):
            continue
        if all(target != caller_path for caller_path, _, _ in route):
            yield from workflow_job_routes(target, workflows, route)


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
    if path.name == "web-complexity-trusted.yml" and job_id == "complexity" and "${{" in name:
        # Interpret only the validated routing contract. Unknown expressions
        # must remain unmatched instead of silently dropping timeout coverage.
        try:
            validate_metadata_routing(workflow)
        except (AssertionError, KeyError, TypeError):
            return name
        return REQUIRED_CHECK
    if path.name == "cla-policy-guard.yml" and job_id == "validate":
        from test_cla_guard_metadata_routing import (
            REQUIRED_CHECK as CLA_REQUIRED_CHECK,
            validate_metadata_routing as validate_cla_metadata_routing,
        )
        try:
            validate_cla_metadata_routing(workflow)
        except (AssertionError, KeyError, TypeError) as error:
            if "${{" in str(name) or "if" in job:
                raise ValueError("CLA metadata route violates its condition/name contract") from error
        else:
            return CLA_REQUIRED_CHECK
    if isinstance(name, str) and "${{" in name:
        # A name that differs only on an ignored edit or label (backend-migrations' gate) is the check's
        # name on a push, as on feat-cmux-next. Unknown expressions stay unmatched rather than silently
        # drop coverage.
        from test_ci_pr_runs_cancel_superseded import ExpressionError, pr_context, resolve

        try:
            for event in ("pull_request_target", "pull_request"):
                if event in (workflow.get("on", workflow.get(True)) or {}):
                    return str(resolve(name, pr_context(workflow, event, 101, 1)))
        except (ExpressionError, KeyError, IndexError, TypeError, ValueError):
            return name
    return name


def required_check_owners(
    workflows: dict[Path, dict], contexts: tuple[str, ...], failures: list[str]
) -> dict[str, set[Path]]:
    """Associate a check with the workflow whose trigger starts its job route."""
    owners: dict[str, set[Path]] = {}
    for path in workflows:
        for route in workflow_job_routes(path, workflows):
            try:
                context = " / ".join(
                    str(context_of(job_id, job, job_path, workflows[job_path]))
                    for job_path, job_id, job in route
                )
            except ValueError as error:
                _, job_id, _ = route[-1]
                failures.append(f"{path.name}:{job_id}: {error}")
                continue
            if context in contexts:
                owners.setdefault(context, set()).add(path)
    return owners


def main() -> int:
    workflows = {p: load(p) for p in sorted(WORKFLOWS.glob("*.y*ml"))}
    failures: list[str] = []
    owners = required_check_owners(workflows, REQUIRED_CONTEXTS, failures)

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
        # A group is the requirement; what it does with a superseded run is
        # the workflow's call. repair-nightly-appcast-content-types.yml sets
        # cancel-in-progress: false on purpose because it writes to R2, and
        # serializing is as good an answer as cancelling.
        if not workflow.get("concurrency"):
            failures.append(
                f"{path.relative_to(ROOT)} runs on pull_request with no "
                "concurrency group, so every push leaves the superseded run "
                "running"
            )

    if failures:
        print("unbounded CI:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1

    print(
        f"{len(REQUIRED_CONTEXTS)} required and always-bounded checks are bounded; "
        "every pull_request workflow has a concurrency group"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
