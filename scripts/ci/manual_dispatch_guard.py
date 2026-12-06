#!/usr/bin/env python3
"""Stop manual CI dispatches superseded by an open pull-request run."""
from __future__ import annotations

import dataclasses
import json
import os
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Mapping, Sequence

# gh_http.py and deadline_http.py sit beside this script; a run with -I leaves this directory off sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
import gh_http  # noqa: E402


@dataclasses.dataclass(frozen=True)
class Decision:
    cancel: bool
    reason: str


LEGACY_FULL_SUITE_MARKER_JOB = "full-suite-coverage"
CHANGES_JOB = "changes"
FULL_SUITE_MARKER_STEP = "Mark full-suite coverage"


def _completed_successfully(item: Mapping[str, Any]) -> bool:
    return item.get("status") == "completed" and item.get("conclusion") == "success"


def _named_steps(job: Mapping[str, Any], name: str) -> list[Mapping[str, Any]]:
    steps = job.get("steps")
    if not isinstance(steps, list):
        return []
    return [
        step for step in steps
        if isinstance(step, Mapping) and str(step.get("name", "")) == name
    ]


def has_covering_ci_run(
    runs: Sequence[Mapping[str, Any]], sha: str, fingerprint: str
) -> bool:
    """Whether an active or successful PR run has equivalent coverage."""
    return any(
        item.get("event") == "pull_request"
        and item.get("head_sha") == sha
        and item.get("full_suite") is True
        and item.get("coverage_fingerprint") == fingerprint
        and (item.get("status") != "completed" or item.get("conclusion") == "success")
        for item in runs
    )


def decide(*, event: str, repository: str, ref_name: str, sha: str,
           pull_requests: Sequence[Mapping[str, Any]],
           normal_ci_runs: Sequence[Mapping[str, Any]] = (),
           coverage_fingerprint: str = "") -> Decision:
    """Return the cancellation decision without network or environment access."""
    if event != "workflow_dispatch":
        return Decision(False, "not a manual dispatch")
    matching = [
        item for item in pull_requests
        if item.get("state", "open") == "open"
        and (item.get("head") or {}).get("repo", {}).get("full_name") == repository
        and (item.get("head") or {}).get("ref") == ref_name
    ]
    if not matching:
        return Decision(False, "no open pull request for this branch")
    if any((item.get("head") or {}).get("sha") == sha for item in matching):
        if coverage_fingerprint and has_covering_ci_run(
            normal_ci_runs, sha, coverage_fingerprint
        ):
            return Decision(True, "pull request run covers this head")
        return Decision(False, "pull request head matches but equivalent CI coverage is not present")
    return Decision(True, "branch moved past the pull request head")


class GitHub:
    def __init__(self, token: str, repository: str):
        self.repository = repository
        self.headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "User-Agent": "cmux-manual-dispatch-guard",
        }

    def _request(self, path: str, method: str = "GET") -> Any:
        request = urllib.request.Request(
            "https://api.github.com" + path, headers=self.headers, method=method
        )
        # The whole call ends within 15 s, a trickled answer included,
        # asked again on a refusal that can change (gh_http).
        _, body, _ = gh_http.request(request, 15, raise_errors=True)
        if method == "POST":
            return None
        return json.loads(body)

    def open_pull_requests(self, ref_name: str) -> list[Mapping[str, Any]]:
        owner = self.repository.split("/", 1)[0]
        query = urllib.parse.quote(f"{owner}:{ref_name}", safe="")
        return self._request(
            f"/repos/{self.repository}/pulls?state=open&head={query}&per_page=100"
        )

    def normal_ci_runs(self, sha: str) -> list[Mapping[str, Any]]:
        query = urllib.parse.urlencode(
            {"event": "pull_request", "head_sha": sha, "per_page": "100"}
        )
        body = self._request(
            f"/repos/{self.repository}/actions/workflows/ci.yml/runs?{query}"
        )
        runs = body.get("workflow_runs", []) if isinstance(body, Mapping) else []
        for run in runs:
            try:
                jobs = self._request(
                    f"/repos/{self.repository}/actions/runs/{run['id']}/jobs?per_page=100"
                )
                jobs_list = jobs.get("jobs", []) if isinstance(jobs, Mapping) else []
                legacy_marker_jobs = [
                    job for job in jobs_list
                    if isinstance(job, Mapping)
                    and str(job.get("name", "")) == LEGACY_FULL_SUITE_MARKER_JOB
                ]
                changes_jobs = [
                    job for job in jobs_list
                    if isinstance(job, Mapping)
                    and str(job.get("name", "")) == CHANGES_JOB
                ]
                changes_marker_steps = [
                    step
                    for job in changes_jobs
                    for step in _named_steps(job, FULL_SUITE_MARKER_STEP)
                ]
                # The old marker was a downstream job, so it could not exist
                # until `changes` had completed successfully. Keep that exact
                # boundary for the in-job marker: a successful step followed
                # by a later changes failure must not suppress a manual run.
                changes_full_suite = any(
                    _completed_successfully(job)
                    and any(_completed_successfully(step) for step in _named_steps(job, FULL_SUITE_MARKER_STEP))
                    for job in changes_jobs
                )
                legacy_full_suite = any(
                    job.get("status") != "completed" or job.get("conclusion") == "success"
                    for job in legacy_marker_jobs
                )
                run["full_suite"] = changes_full_suite or legacy_full_suite
                marker_present = bool(legacy_marker_jobs or changes_marker_steps)
                run["coverage_fingerprint"] = (
                    str(run.get("display_title", ""))
                    if marker_present and str(run.get("display_title", "")).startswith("v1;")
                    else ""
                )
            except (KeyError, OSError, ValueError, TypeError):
                run["full_suite"] = False
                run["coverage_fingerprint"] = ""
        return runs

    def cancel(self, run_id: str) -> None:
        self._request(f"/repos/{self.repository}/actions/runs/{run_id}/cancel", "POST")


def _refused(error: BaseException) -> str:
    """ERROR with GitHub's reason when it is an HTTP refusal (scripts/ci/github_refusal.py)."""
    try:
        from github_refusal import describe  # noqa: PLC0415 - a log line only; a checkout without it says less
    except ImportError:
        return str(error)
    return describe(error)


def main(env: Mapping[str, str] | None = None, *, check_only: bool = False) -> int:
    env = os.environ if env is None else env
    expected_path = env.get("SOURCE_WORKFLOW_PATHS", ".github/workflows/ci.yml")
    if env.get("SOURCE_WORKFLOW_PATH", expected_path) != expected_path:
        print("manual dispatch guard: unexpected source workflow", file=sys.stderr)
        return 0
    event = env.get("SOURCE_EVENT_NAME", env.get("GITHUB_EVENT_NAME", ""))
    if event != "workflow_dispatch":
        return 0
    token = env.get("GH_TOKEN", "")
    repository = env.get("SOURCE_REPOSITORY", env.get("GITHUB_REPOSITORY", ""))
    if not token or not repository:
        print("::warning title=manual dispatch guard::missing GitHub token or repository", file=sys.stderr)
        return 0
    try:
        api = GitHub(token, repository)
        ref_name = env.get("SOURCE_REF_NAME", env.get("GITHUB_REF_NAME", ""))
        sha = env.get("SOURCE_SHA", env.get("GITHUB_SHA", ""))
        run_id = env.get("SOURCE_RUN_ID", env.get("GITHUB_RUN_ID", ""))
        coverage_fingerprint = env.get("SOURCE_COVERAGE_FINGERPRINT", "")
        pull_requests = api.open_pull_requests(ref_name)
        matching_sha = any(
            (item.get("head") or {}).get("sha") == sha
            and item.get("state", "open") == "open"
            and (item.get("head") or {}).get("repo", {}).get("full_name") == repository
            and (item.get("head") or {}).get("ref") == ref_name
            for item in pull_requests
        )
        normal_ci_runs = api.normal_ci_runs(sha) if matching_sha else []
        decision = decide(
            event=event,
            repository=repository,
            ref_name=ref_name,
            sha=sha,
            pull_requests=pull_requests,
            normal_ci_runs=normal_ci_runs,
            coverage_fingerprint=coverage_fingerprint,
        )
        print(f"manual dispatch: {decision.reason}", file=sys.stderr)
        if decision.cancel:
            if check_only:
                return 1
            api.cancel(run_id)
    except Exception as error:  # noqa: BLE001 - fail open keeps CI available
        print(f"::warning title=manual dispatch guard::{_refused(error)}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(check_only="--check-only" in sys.argv[1:]))
