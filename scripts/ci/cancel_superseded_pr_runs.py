#!/usr/bin/env python3
"""Cancel a pull request's runs on its older heads the moment a newer head is pushed.

Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period."

Each workflow's `concurrency: cancel-in-progress` only cancels an older head's run once that workflow's own run on
the new head is created. Workflows the router or a later event starts begin minutes after the push, and the older
head's jobs run until then. On the 24 h to 2026-11-25T23Z, 69k job-minutes (about 46 per merged pull request) ran
after a newer head of the same pull request was pushed (/tmp/ci140/split.md, cause "superseded head").
scripts/ci/shed_superseded_runs.py sweeps every 10 minutes but stops only runs that never started.

.github/workflows/ci-pr-superseded-cancel.yml runs this on every `synchronize` of a same-repository pull request:
it lists the head branch's queued and running runs once per status and cancels each one verdict() names.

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
import json
import os
import sys
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
from shed_superseded_runs import LANE_EVENTS, PROTECTED_BRANCH, PROTECTED_WORKFLOW  # noqa: E402

API = "https://api.github.com"
ACTIVE = ("queued", "in_progress", "waiting", "pending", "requested")
# The statuses a pass lists: ACTIVE less `requested`, which no run holds for longer than its creation.
LISTED = ("queued", "in_progress", "waiting", "pending")
POOL_FLOOR = 100
# github.token's pool is the repository's 1,000 an hour; this cleanup leaves the last 300 to the CI-critical callers.
GITHUB_TOKEN_FLOOR = 300
EVENTS = frozenset(LANE_EVENTS) | {"pull_request_target"}
SELF_PATH = ".github/workflows/ci-pr-superseded-cancel.yml"
# Workflows whose superseded pull request runs are deliberately not cancelled, each with its reason. This is the one
# list: tests/test_ci_pr_runs_cancel_superseded.py reads it as ALLOWED (no cancel-in-progress group of their own) and
# KEEP_PATHS below is made from it, so this script never cancels a run that guard lets keep running (cmux#81972 put
# private-names.yml in the guard's own copy only, and this script went on cancelling its check runs).
NO_CANCEL_WORKFLOWS: dict[str, str] = {
    # Debounce runs supersede themselves and exit 0 (next_batch.py `superseded`); a cancel would read as a red run. cmux#5165
    # cut this entry before cmux#76370 deleted the workflow, which turned this guard red on every cmux PR (2026-12-12).
    # It stays while the file exists and is RETIRING, so the ALLOWED check passes once cmux#76370 removes it too.
    "cmux-next-batch.yml": "debounce runs supersede themselves; the batch is never cancelled",
    # A cancelled check run stays on the head beside the newer run's success, and the bot-approve gate and the land
    # queue read it as a red (cmux#76115, cmux#76273); each run is a ~10 s read of its own event's title and body.
    "private-names.yml": "a cancelled check run reads as a red to the approve gate and land queue; each run is ~10 s",
    # One image bake and boot per pull request (#65993): a newer push queues behind the running one, which is never
    # cancelled, so its always() cleanup deletes the staging VM and image it made.
    "cloud-vm-image-canary.yml": "a running bake is never cancelled, so its always() cleanup removes its staging VM and image",
}
# Workflows whose superseded pull request runs are kept on purpose: every NO_CANCEL_WORKFLOWS entry, and opt-in
# measurements and drills whose own group queues a newer head behind the live run.
KEEP_PATHS = frozenset({f".github/workflows/{name}" for name in NO_CANCEL_WORKFLOWS} | {
    # Kill-mid-move drills on real staging machines (PR #51760): its group queues a newer head behind a live run
    # (cancel-in-progress: false), since a drill cancelled mid-move uploads nothing and leaves its machines behind.
    ".github/workflows/cloud-move-kill.yml",
    ".github/workflows/chat-open-perf-report.yml",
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
    status, raw, headers = deadline_http.request(req, 20)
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

    def call(self, method: str, url: str) -> tuple[int, Any]:
        """One answer from the first token that gives one; (0, None) when every token is held."""
        for label, token, floor in self.tokens:
            if label in self.held:
                continue
            code, body, headers = call(method, url, token)
            self.calls[label] = self.calls.get(label, 0) + 1
            left = (headers.get("x-ratelimit-remaining") if headers is not None else None) or ""
            text = json.dumps(body).lower() if body is not None else ""
            if code in (403, 429) and (left == "0" or "rate limit" in text):
                self.held[label] = f"spent ({code})"
                continue
            if code == 403:
                continue  # this token may not do it (a pool App without actions: write): the next one may
            if left.isdigit() and int(left) <= floor:
                self.held[label] = f"at its floor ({left} left <= {floor})"
            return code, body
        return 0, None

    def all_held(self) -> bool:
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
    for status in LISTED:
        query = urllib.parse.urlencode({"branch": branch, "status": status, "per_page": 100})
        try:
            code, body = tokens.call("GET", f"{API}/repos/{repo}/actions/runs?{query}")
        except Exception as error:  # noqa: BLE001 - a failed list cancels nothing; the push's own runs still run
            print(f"::warning::listing {status} runs failed: {error}")
            continue
        if code != 200 or not isinstance(body, dict):
            print(f"::warning::listing {status} runs answered {code}")
            continue
        for run in body.get("workflow_runs") or []:
            runs[run["id"]] = run
    cancelled = 0
    lines = []
    for run in runs.values():
        why = verdict(run, repo, branch, head, self_id)
        if why != "cancel":
            continue
        code = 0
        if not dry:
            if tokens.all_held():
                lines.append(f"| {run['id']} | {run.get('name')} | {(run.get('head_sha') or '')[:10]}"
                             f" | {run.get('status')} | not sent: every token held |")
                continue
            try:
                code, _ = tokens.call("POST", f"{API}/repos/{repo}/actions/runs/{run['id']}/cancel")
            except Exception as error:  # noqa: BLE001 - one failed cancel never stops the others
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
