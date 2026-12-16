#!/usr/bin/env python3
"""Check whether retry-nightly-next should defer to a post-run sealed-checkpoint rerun.

When attempt 1 of a nightly-next push run sealed its notarized DMG into
`nightly-sealed-arm64-<run_id>-1` before failing during verification (e.g. step 115),
dispatching a brand-new `workflow_dispatch` rebuild throws away 50 minutes of work.

Exits 0 ONLY when:
  1. This run is attempt 1 of a `push` event,
  2. Run `<run_id>` holds an unexpired `nightly-sealed-arm64-<run_id>-1` artifact, and
  3. Default branch `main` carries `rerun-sealed-nightly-next:` in
     `.github/workflows/auto-resume-nightly-notarization.yml` so the post-run
     `workflow_run` job will automatically call `rerun-failed-jobs`.

Any other state or API error exits 1 (fail-open to the existing `workflow_dispatch` retry).
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess

RUN_ID_RE = re.compile(r"^[1-9][0-9]*$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$", re.IGNORECASE)
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
RERUN_WORKFLOW_PATH = ".github/workflows/auto-resume-nightly-notarization.yml"
RERUN_JOB_MARKER = "rerun-sealed-nightly-next:"


def artifact_name(run_id: str) -> str:
    return f"nightly-sealed-arm64-{run_id}-1"


def gh_api_json(endpoint: str) -> dict:
    result = subprocess.run(
        ["gh", "api", endpoint],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
    )
    if result.returncode != 0:
        raise RuntimeError(f"gh api {endpoint} failed (exit {result.returncode}): {result.stderr.strip()}")
    text = result.stdout.strip()
    return json.loads(text) if text else {}


def has_unexpired_sealed_artifact(repo: str, run_id: str) -> bool:
    expected = artifact_name(run_id)
    data = gh_api_json(f"repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100")
    for item in data.get("artifacts") or []:
        if item.get("name") == expected and not item.get("expired"):
            return True
    return False


def main_has_rerun_job(repo: str) -> bool:
    data = gh_api_json(f"repos/{repo}/contents/{RERUN_WORKFLOW_PATH}?ref=main")
    encoded = data.get("content") or ""
    if not encoded:
        return False
    decoded = base64.b64decode(encoded).decode("utf-8", errors="replace")
    return RERUN_JOB_MARKER in decoded


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--attempt", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--event", default=os.environ.get("GITHUB_EVENT_NAME", ""))
    args = parser.parse_args(argv)

    if args.event != "push" or args.attempt != "1":
        print(f"not suppressing full retry: event={args.event!r} attempt={args.attempt!r}")
        return 1
    if not (REPO_RE.match(args.repo) and RUN_ID_RE.match(args.run_id) and SHA_RE.match(args.sha)):
        print("not suppressing full retry: invalid repo, run id or sha")
        return 1
    try:
        if not has_unexpired_sealed_artifact(args.repo, args.run_id):
            print(f"not suppressing full retry: run {args.run_id} has no unexpired {artifact_name(args.run_id)}")
            return 1
        if not main_has_rerun_job(args.repo):
            print(f"not suppressing full retry: main:{RERUN_WORKFLOW_PATH} lacks {RERUN_JOB_MARKER}")
            return 1
    except Exception as exc:
        print(f"not suppressing full retry (fail-open): {exc}")
        return 1
    print(
        f"suppressing full workflow_dispatch rebuild: run {args.run_id} sealed "
        f"{artifact_name(args.run_id)} and main carries {RERUN_JOB_MARKER[:-1]}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
