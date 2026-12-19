#!/usr/bin/env python3
"""Which checks on a pull request into feat-cmux-next gate its merge, in one machine-readable place.

feat-cmux-next has no required-status-checks rule: what holds a merge is the land step, which waits on every check
run and commit status at the head except the ones it is told gate nothing. That rule lived only in the land step's
code and in .github/post-merge-checks.json, so a reader (a CI speed metric, a dashboard, a person) had to copy it by
hand and could not tell a gating check from an advisory one. scripts/ci/merge_gating_checks.json writes it down:

  advisory_name_pattern     a check run whose workflow name or own job name matches gates nothing
                            (`... (advisory)`, `risk tier`, `risk evidence`).
  advisory_status_prefixes  a commit status whose context starts with one of these gates nothing.
  not_waited_tiers          the merge tiers of .github/post-merge-checks.json whose workflows a merge does not
                            wait for (post_merge while its switch is on; housekeeping always). The names are read
                            from that file, never copied here.
  router_statuses           the commit statuses the pr router posts itself; each gates.
  router_jobs               every job of .github/workflows/pr-router.yml: the check-name prefix its checks report
                            under, the workflow it calls, and whether its checks gate. `check` (and
                            tests/test_merge_gating_checks.py) recomputes this from pr-router.yml, the callee
                            workflows and the tier file, so a new callee, a rename or a tier move fails a pull
                            request until it is written down here.

A finished red of a not-waited or advisory workflow can still hold a merge when GitHub requires it; this file
answers which checks a merge waits for, which is what a time-to-green number needs.

    python3 scripts/ci/merge_gating_checks.py show    # the resolved rule, as JSON
    python3 scripts/ci/merge_gating_checks.py check   # exit 1 when router_jobs is stale
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
SPEC = ROOT / "scripts" / "ci" / "merge_gating_checks.json"
TIERS = ROOT / ".github" / "post-merge-checks.json"
WORKFLOWS = ROOT / ".github" / "workflows"

_NAME = re.compile(r"^name:\s*(.+?)\s*$", re.MULTILINE)


def load(path: Path = SPEC) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def advisory_pattern(spec: dict[str, Any]) -> re.Pattern[str]:
    return re.compile(spec["advisory_name_pattern"], re.IGNORECASE)


def not_waited(spec: dict[str, Any], tiers_path: Path = TIERS) -> frozenset[str]:
    """Workflow names a merge does not wait for, read from the tier file the spec names."""
    tier = json.loads(tiers_path.read_text(encoding="utf-8")).get("merge_tier") or {}
    names: set[str] = set()
    for key in spec["not_waited_tiers"]:
        if key == "post_merge" and tier.get("switch") != "on":
            continue
        names |= {entry["workflow"] for entry in (tier.get(key) or {}).values()}
    return frozenset(names)


def workflow_name(file_name: str, workflows: Path = WORKFLOWS) -> str:
    """A workflow file's top-level `name:`, unquoted; the file name when it has none (GitHub's own fallback)."""
    path = workflows / file_name
    match = _NAME.search(path.read_text(encoding="utf-8"))
    if not match:
        return f".github/workflows/{file_name}"
    value = match.group(1)
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        value = value[1:-1]
    return value


def gates_check_run(workflow: str | None, name: str, spec: dict[str, Any], waived: frozenset[str]) -> bool:
    """True when a check run NAME of the Actions workflow WORKFLOW (None: not an Actions run) holds a merge."""
    pattern = advisory_pattern(spec)
    if any(isinstance(said, str) and pattern.search(said) for said in (workflow, name)):
        return False
    return workflow not in waived


def gates_status(context: str, spec: dict[str, Any]) -> bool:
    """True when a commit status CONTEXT holds a merge."""
    if context.startswith(tuple(spec["advisory_status_prefixes"])):
        return False
    return not advisory_pattern(spec).search(context)


ROUTER_WORKFLOW = WORKFLOWS / "pr-router.yml"


OVERLAY_JOB = "ci-infra-overlay"


def expected_router_jobs(spec: dict[str, Any], router_workflow: Path = ROUTER_WORKFLOW, tiers_path: Path = TIERS,
                         workflows: Path = WORKFLOWS) -> dict[str, dict[str, Any]]:
    """router_jobs as pr-router.yml, the callee workflow files and the tier file say it should read.

    A callee's check runs report under the router's run as `<caller job name> / <callee job name>`, so each entry
    names that prefix (check_prefix), the callee workflow's own `name:` (workflow, null for a job of the router
    itself) and whether its checks gate a merge."""
    import yaml  # only the drift check reads YAML; the predicates above need nothing outside the standard library

    waived = not_waited(spec, tiers_path)
    jobs = (yaml.load(router_workflow.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}).get("jobs") or {}
    out: dict[str, dict[str, Any]] = {}
    for job_id in sorted(jobs):
        job = jobs[job_id] or {}
        prefix = str(job.get("name") or job_id)
        uses = job.get("uses")
        callee = workflow_name(uses.rsplit("/", 1)[-1], workflows) if isinstance(uses, str) and uses.startswith(
            "./.github/workflows/") else None
        gates = gates_check_run(callee, prefix, spec, waived) and gates_check_run(None, prefix, spec, waived)
        out[job_id] = {"check_prefix": prefix, "workflow": callee, "gates": gates}
    return out


def drift(spec: dict[str, Any], **paths: Path) -> list[str]:
    """What router_jobs gets wrong, one line each; empty when it matches the router."""
    want = expected_router_jobs(spec, **paths)
    have = spec.get("router_jobs") or {}
    # RFD 0284 step 2: each workflow whose jobs read scripts/ci carries a ci-infra-overlay job (the reusable
    # ci-infra-overlay.yml) that fetches cmux-infra's copy at ci-stable. It is plumbing, not a router lane, and gates
    # like any check run; it is never listed, so this holds with or without it in pr-router.yml.
    want.pop(OVERLAY_JOB, None)
    have = {k: v for k, v in have.items() if k != OVERLAY_JOB}
    lines = []
    for job_id in sorted(set(want) | set(have)):
        if job_id not in have:
            lines.append(f"router job {job_id}: in pr-router.yml, not listed; add {json.dumps(want[job_id])}")
        elif job_id not in want:
            lines.append(f"router job {job_id}: listed, but pr-router.yml has no such job; drop it")
        elif have[job_id] != want[job_id]:
            lines.append(f"router job {job_id}: listed as {json.dumps(have[job_id])}, is {json.dumps(want[job_id])}")
    return lines


def main(argv: list[str]) -> int:
    command = argv[1] if len(argv) > 1 else "show"
    spec = load()
    if command == "show":
        resolved = dict(spec)
        resolved["not_waited_workflows"] = sorted(not_waited(spec))
        print(json.dumps(resolved, indent=2))
        return 0
    if command == "check":
        lines = drift(spec)
        for line in lines:
            print(f"FAIL: {line}")
        if not lines:
            print("PASS: scripts/ci/merge_gating_checks.json matches pr-router.yml and the merge tiers")
        return 1 if lines else 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
