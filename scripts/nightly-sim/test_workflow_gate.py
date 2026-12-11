"""Tests for the fast workflow graph gate."""
from __future__ import annotations

import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import workflow_gate  # noqa: E402


def _wf(jobs, events=None):
    return {"on": events or {"pull_request": {}}, "jobs": jobs}


def _job(*steps, **extra):
    return {"runs-on": "ubuntu-latest", "steps": list(steps), **extra}


def test_routes_include_yaml_on_boolean_key():
    assert workflow_gate.workflow_events({True: {"push": {}, "pull_request": {}}}) == ["push", "pull_request"]


def test_unreachable_event_route_is_reported():
    findings = workflow_gate.route_findings(_wf({"never": _job({"run": "echo no"}, **{"if": "false"})}))
    assert {f["rule"] for f in findings} == {"event-route-missing"}


def test_needs_outputs_and_scripts_use_existing_lint():
    wf = _wf({
        "a": _job({"run": "echo ok"}),
        "b": _job({"run": "python3 scripts/does-not-exist.py"}, needs="a"),
    })
    findings = workflow_gate.lint.lint(wf, ROOT, None)
    assert any(f["rule"] == "script-missing" for f in findings)


def test_shared_literal_lock_between_parallel_jobs_is_reported():
    wf = _wf({
        "a": _job({"run": "flock build.lock echo a"}),
        "b": _job({"run": "flock build.lock echo b"}),
    })
    findings = workflow_gate.shared_resource_findings(wf)
    assert len(findings) == 1
    assert findings[0]["rule"] == "shared-lock-or-dir"


def test_shared_resource_is_allowed_when_ordered_or_run_scoped():
    ordered = _wf({
        "a": _job({"run": "flock build.lock echo a"}),
        "b": _job({"run": "flock build.lock echo b"}, needs="a"),
    })
    assert not workflow_gate.shared_resource_findings(ordered)
    scoped = _wf({
        "a": _job({"run": "mkdir -p /tmp/build"}, concurrency={"group": "build-${{ github.run_id }}"}),
        "b": _job({"run": "mkdir -p /tmp/build"}, concurrency={"group": "build-${{ github.run_id }}"}),
    })
    assert not workflow_gate.shared_resource_findings(scoped)
