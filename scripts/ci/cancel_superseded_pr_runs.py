#!/usr/bin/env python3
"""Cancel a pull request's runs on its older heads the moment a newer head is pushed.

Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period."

Each workflow's `concurrency: cancel-in-progress` only cancels an older head's run once that workflow's own run on
the new head is created. Workflows the router or a later event starts begin minutes after the push, and the older
head's jobs run until then. On the 24 h to 2026-11-25T23Z, 69k job-minutes (about 46 per merged pull request) ran
after a newer head of the same pull request was pushed (/tmp/ci140/split.md, cause "superseded head").
scripts/ci/shed_superseded_runs.py sweeps every 10 minutes but stops only runs that never started.

.github/workflows/ci-pr-superseded-cancel.yml runs this on every `synchronize` of a same-repository pull request:
it lists the branch's active runs, then checks the live branch before acting on verdict()'s candidates.
A delayed synchronize event can otherwise mistake its successor for an older head.

A run is cancelled only when every rule holds (verdict()):
  - it is queued or running, and its commit is not the pushed head (the current head is never touched),
  - run_attempt 1 (a rerun someone asked for at that head finishes),
  - event pull_request, pull_request_target, push or workflow_run (shed_superseded_runs.LANE_EVENTS plus the
    target twin), never workflow_dispatch (a lane's `cmux-ci test` at a pinned head) or a schedule,
  - the run's head is this repository and its branch the pull request's head branch, never a protected branch,
  - not a nightly/dev/release/deploy/publish/sign workflow (shed_superseded_runs.PROTECTED_WORKFLOW), not a
    workflow that keeps superseded runs on purpose (KEEP_PATHS) and not this workflow.
A pull request labelled no-janitor keeps everything (the workflow skips the job).

Its calls go out on the CI pool Apps' tokens first (GH_TOKENS: secrets.CI_POOL_TOKEN_1 and _2, each its own
hourly pool), and the job's github.token (GH_TOKEN) is the last: that pool is the repository's 1,000 an hour, shared
by every workflow here, and was spent with its reset 3560 s away when cmux ios verify's dispatch needed it (#65985,
run 46206389886; Leo, 2026-11-29: "why are we getting rate limited"). Each token stops at a floor read from its own
x-ratelimit-remaining: a pool token at POOL_FLOOR, github.token at GITHUB_TOKEN_FLOOR, a reserve this cleanup never
spends so CI-critical dispatches and status posts still have it. A token at its floor, spent (403/429 with
remaining 0) or refused (403 without the permission) passes the call to the next; with every token held the pass
stops, lists or cancels nothing more and says so. It lists queued, in_progress, waiting and pending runs (a
`requested` run is created and moved on within seconds; it was a fifth list on every push that matched nothing a
pass could act on). At the end it prints one `app-spend-pool: github-token ...` line from GET /rate_limit (free).

usage: cancel_superseded_pr_runs.py [--dry-run]
env:   GH_TOKEN GH_REPO PR_HEAD_REF PR_HEAD_SHA [GH_TOKENS] [POOL_FLOOR] [GITHUB_TOKEN_FLOOR] [SELF_RUN_ID]
       [DRY_RUN=true]
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import sys
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from shed_superseded_runs import LANE_EVENTS, PROTECTED_BRANCH, PROTECTED_WORKFLOW  # noqa: E402

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=8)

API = "https://api.github.com"
ACTIVE = ("queued", "in_progress", "waiting", "pending", "requested")
# The statuses a pass lists: ACTIVE less `requested`, which no run holds for longer than its creation.
LISTED = ("queued", "in_progress", "waiting", "pending")
POOL_FLOOR = 100
# github.token's pool is the repository's 1,000 an hour; this cleanup leaves the last 300 to the CI-critical callers.
GITHUB_TOKEN_FLOOR = 300
EVENTS = frozenset(LANE_EVENTS) | {"pull_request_target"}
SELF_PATH = ".github/workflows/ci-pr-superseded-cancel.yml"
# Workflows whose superseded pull request runs are kept on purpose (tests/test_ci_pr_runs_cancel_superseded.py
# ALLOWED has each reason): debounce runs that end themselves, opt-in measurements a new head runs beside.
KEEP_PATHS = frozenset({
    # A running image bake is never cancelled, so its always() cleanup removes its staging VM and image.
    ".github/workflows/cloud-vm-image-canary.yml",
    # Kill-mid-move drills on real staging machines (PR #51760): its group queues a newer head behind a live run
    # (cancel-in-progress: false), since a drill cancelled mid-move uploads nothing and leaves its machines behind.
    ".github/workflows/cloud-move-kill.yml",
    ".github/workflows/chat-open-perf-report.yml",
    # Debounce runs end themselves (next_batch.py `superseded`); kept until cmux#76370 deletes the workflow.
    ".github/workflows/cmux-next-batch.yml",
    # A cancelled private-names check reads as a red to the approve gate and the land queue; each run is ~10 s.
    ".github/workflows/private-names.yml",
})


def verdict(run: dict[str, Any], repo: str, branch: str, head_sha: str, self_run_id: int | None = None) -> str:
    """Why RUN is kept ("keep:...") or "cancel". Pure: no I/O."""
    if self_run_id is not None and run.get("id") == self_run_id:
        return "keep:self"
    if run.get("status") not in ACTIVE:
        return f"keep:status-{run.get('status')}"
    sha = run.get("head_sha") or ""
    if not head_sha or not sha or sha == head_sha:
        return "keep:head"
    if (run.get("run_attempt") or 1) > 1:
        return "keep:attempt"
    if run.get("event") not in EVENTS:
        return f"keep:event-{run.get('event')}"
    if (run.get("head_repository") or {}).get("full_name") != repo:
        return "keep:fork"
    run_branch = run.get("head_branch") or ""
    if not branch or run_branch != branch or PROTECTED_BRANCH.match(run_branch):
        return "keep:branch"
    path = run.get("path") or ""
    if path == SELF_PATH or path in KEEP_PATHS:
        return "keep:workflow"
    if PROTECTED_WORKFLOW.search(run.get("name") or "") or PROTECTED_WORKFLOW.search(path):
        return "keep:protected-workflow"
    return "cancel"


def call(method: str, url: str, token: str) -> tuple[int, Any, Any]:
    req = urllib.request.Request(url, method=method, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    status, raw, headers = _HTTP_POOL.request(req, 20)
    try:
        return status, json.loads(raw or b"null"), headers
    except ValueError:
        return status, None, headers


class Tokens:
    """The pass's tokens in order, each its own pool with its own floor; held ones are passed over."""

    def __init__(self, tokens: list[tuple[str, str, int]]) -> None:
        self.tokens = tokens  # (label, token, floor)
        self.held: dict[str, str] = {}
        self.calls: dict[str, int] = {}
        self._lock = threading.Lock()
        self._refused_methods: set[tuple[str, str]] = set()

    def call(self, method: str, url: str) -> tuple[int, Any]:
        """One answer from the first token that gives one; (0, None) when every token is held."""
        for label, token, floor in self.tokens:
            with self._lock:
                if label in self.held or (label, method) in self._refused_methods:
                    continue
            code, body, headers = call(method, url, token)
            left = (headers.get("x-ratelimit-remaining") if headers is not None else None) or ""
            text = json.dumps(body).lower() if body is not None else ""
            with self._lock:
                self.calls[label] = self.calls.get(label, 0) + 1
                if code in (403, 429) and (left == "0" or "rate limit" in text):
                    self.held[label] = f"spent ({code})"
                    continue
                if code == 403:
                    if method != "GET":
                        self._refused_methods.add((label, method))
                    continue  # this token may not do it (a pool App without actions: write): the next one may
                if left.isdigit() and int(left) <= floor:
                    self.held[label] = f"at its floor ({left} left <= {floor})"
            return code, body
        return 0, None

    def all_held(self) -> bool:
        with self._lock:
            return len(self.held) == len(self.tokens)


def tokens_from_env() -> list[tuple[str, str, int]]:
    def floor(name: str, default: int) -> int:
        value = os.environ.get(name, "")
        return int(value) if value.isdigit() else default
    pools = [t for t in os.environ.get("GH_TOKENS", "").split() if t]
    out = [(f"pool-{i + 1}", t, floor("POOL_FLOOR", POOL_FLOOR)) for i, t in enumerate(pools)]
    token = os.environ.get("GH_TOKEN", "")
    if token and token not in pools:
        out.append(("github-token", token, floor("GITHUB_TOKEN_FLOOR", GITHUB_TOKEN_FLOOR)))
    return out


def pool_line(token: str) -> str:
    """app-spend-pool's line for github.token's pool, from GET /rate_limit (it counts against no hour)."""
    try:
        code, body, _ = call("GET", f"{API}/rate_limit", token)
    except Exception as error:  # noqa: BLE001 - the ledger line is a measurement, never the pass's outcome
        return f"app-spend-pool: github-token unread ({error})"
    core = (((body.get("resources") or {}).get("core") or {}) if code == 200 and isinstance(body, dict) else {})
    if not core:
        return f"app-spend-pool: github-token unread (HTTP {code})"
    return (f"app-spend-pool: github-token at={int(time.time())} limit={core.get('limit')} used={core.get('used')}"
            f" remaining={core.get('remaining')} reset={core.get('reset')}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    tokens = Tokens(tokens_from_env())
    repo = os.environ.get("GH_REPO", "")
    branch = os.environ.get("PR_HEAD_REF", "")
    head = os.environ.get("PR_HEAD_SHA", "")
    self_id = int(os.environ["SELF_RUN_ID"]) if os.environ.get("SELF_RUN_ID", "").isdigit() else None
    dry = args.dry_run or os.environ.get("DRY_RUN") == "true"
    if not (tokens.tokens and repo and branch and head):
        print("::notice::missing GH_TOKEN, GH_REPO, PR_HEAD_REF or PR_HEAD_SHA; nothing cancelled")
        return 0
    runs: dict[int, dict[str, Any]] = {}

    def _list_status(status: str) -> tuple[str, int, Any, Exception | None]:
        query = urllib.parse.urlencode({"branch": branch, "status": status, "per_page": 100})
        try:
            code, body = tokens.call("GET", f"{API}/repos/{repo}/actions/runs?{query}")
            return status, code, body, None
        except Exception as error:  # noqa: BLE001 - a failed list cancels nothing; the push's own runs still run
            return status, 0, None, error

    listed_results: list[tuple[str, int, Any, Exception | None]] = []
    if LISTED:
        # Probe the first status before fanning out so a spent/floored token stops before issuing parallel calls.
        listed_results.append(_list_status(LISTED[0]))
        rest_statuses = LISTED[1:]
        if rest_statuses:
            if tokens.all_held():
                listed_results.extend((status, 0, None, None) for status in rest_statuses)
            else:
                with concurrent.futures.ThreadPoolExecutor(max_workers=len(rest_statuses)) as pool:
                    listed_results.extend(pool.map(_list_status, rest_statuses))
    for status, code, body, error in listed_results:
        if error is not None:
            print(f"::warning::listing {status} runs failed: {error}")
            continue
        if code != 200 or not isinstance(body, dict):
            print(f"::warning::listing {status} runs answered {code}")
            continue
        for run in body.get("workflow_runs") or []:
            runs[run["id"]] = run
    cancelled = 0
    lines = []
    candidates = [run for run in runs.values() if verdict(run, repo, branch, head, self_id) == "cancel"]
    if candidates:
        # Take the snapshot after the last list. A later push cannot introduce
        # its new run into this fixed candidate set. Do one read per batch.
        ref = urllib.parse.quote(branch, safe="")
        try:
            code, live = tokens.call("GET", f"{API}/repos/{repo}/branches/{ref}")
        except Exception:  # noqa: BLE001 - housekeeping must leave the PR green
            code, live = 0, None
        if not (code == 200 and isinstance(live, dict) and live.get("name") == branch
                and live.get("protected") is False and isinstance(live.get("commit"), dict)
                and live["commit"].get("sha") == head):
            print("::notice::branch moved, protected or unreadable; skipping superseded cancellation")
            candidates = []

    def _cancel_one(run: dict[str, Any]) -> tuple[dict[str, Any], str, int | None, Exception | None]:
        if dry:
            return run, "dry", 0, None
        if tokens.all_held():
            return run, "held", None, None
        try:
            code, _ = tokens.call("POST", f"{API}/repos/{repo}/actions/runs/{run['id']}/cancel")
            return run, "sent", code, None
        except Exception as error:  # noqa: BLE001 - one failed cancel never stops the others
            return run, "error", None, error

    cancel_results: list[tuple[dict[str, Any], str, int | None, Exception | None]] = []
    if candidates:
        if dry or len(candidates) == 1:
            cancel_results = [_cancel_one(run) for run in candidates]
        else:
            # First candidate checks write permission and token floor before fanning out concurrent cancels.
            cancel_results.append(_cancel_one(candidates[0]))
            rest_candidates = candidates[1:]
            if tokens.all_held():
                cancel_results.extend((run, "held", None, None) for run in rest_candidates)
            else:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(rest_candidates))) as pool:
                    cancel_results.extend(pool.map(_cancel_one, rest_candidates))
    for run, outcome, code, error in cancel_results:
        if outcome == "held":
            lines.append(f"| {run['id']} | {run.get('name')} | {(run.get('head_sha') or '')[:10]}"
                         f" | {run.get('status')} | not sent: every token held |")
            continue
        if outcome == "error":
            print(f"::warning::cancel {run['id']} failed: {error}")
            continue
        cancelled += code == 202
        lines.append(f"| {run['id']} | {run.get('name')} | {(run.get('head_sha') or '')[:10]} | {run.get('status')}"
                     f" | {'dry run' if dry else code} |")
    print(f"{len(runs)} active runs on {branch}; {len(lines)} on older heads than {head[:10]}; {cancelled} cancelled")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and lines:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write("| run | workflow | head | status | cancel |\n|---|---|---|---|---|\n" + "\n".join(lines) + "\n")
    spent = ", ".join(f"{label} {n}" for label, n in tokens.calls.items()) or "none"
    held = "; ".join(f"{label} {why}" for label, why in tokens.held.items())
    print(f"GitHub calls this pass: {spent}" + (f"; held: {held}" if held else ""))
    github_token = os.environ.get("GH_TOKEN", "")
    if github_token:
        print(pool_line(github_token))
    return 0


if __name__ == "__main__":
    sys.exit(main())
