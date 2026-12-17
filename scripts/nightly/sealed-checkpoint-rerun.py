#!/usr/bin/env python3
"""Trigger an automatic failed-job rerun for a nightly-next push with a sealed DMG checkpoint.

Invoked from `.github/workflows/auto-resume-nightly-notarization.yml` on `workflow_run`
`completed` for `Nightly macOS build`. Verifies the failed push run completed attempt 1
in `nightly-next-one`, holds an unexpired `nightly-sealed-arm64-<run_id>-1` artifact,
still matches `refs/heads/nightly-next`, and has no other active or green run for that
commit, then calls `POST repos/<repo>/actions/runs/<run_id>/rerun-failed-jobs`.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess

RUN_ID_RE = re.compile(r"^[1-9][0-9]*$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$", re.IGNORECASE)
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
ACTIVE_STATUSES = {"in_progress", "queued", "waiting", "requested", "pending"}
TARGET_WORKFLOW_PATH = ".github/workflows/nightly.yml"
TARGET_BRANCH = "nightly-next"
TARGET_JOB_NAME = "nightly-next-one"


def artifact_name(run_id: str) -> str:
    return f"nightly-sealed-arm64-{run_id}-1"


def gh_api_json(endpoint: str, *, method: str | None = None) -> dict:
    cmd = ["gh", "api"]
    if method:
        cmd.extend(["-X", method])
    cmd.append(endpoint)
    result = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL)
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


def write_output(values: dict[str, str]) -> None:
    out_path = os.environ.get("GITHUB_OUTPUT")
    if not out_path:
        return
    with Path(out_path).open("a", encoding="utf-8") as handle:
        for key, value in values.items():
            handle.write(f"{key}={value}\n")


def write_summary(line: str) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    with Path(summary_path).open("a", encoding="utf-8") as handle:
        handle.write(line + "\n")


def skip(reason: str) -> int:
    print(f"skip sealed-checkpoint rerun: {reason}")
    write_output({"reran": "false", "reason": reason})
    return 0


def cmd_rerun(args: argparse.Namespace) -> int:
    if not (REPO_RE.match(args.repo) and RUN_ID_RE.match(args.run_id) and SHA_RE.match(args.sha)):
        raise SystemExit("invalid repo, run id or sha")
    if args.source_repo != args.repo:
        return skip("source-repository-mismatch")
    if args.branch != TARGET_BRANCH:
        return skip("branch-not-nightly-next")
    if args.attempt != "1":
        return skip("attempt-not-1")

    run = gh_api_json(f"repos/{args.repo}/actions/runs/{args.run_id}")
    if run.get("path") != TARGET_WORKFLOW_PATH:
        return skip("unexpected-workflow-path")
    if (run.get("repository") or {}).get("full_name") != args.repo:
        return skip("run-repository-mismatch")
    if run.get("event") != "push":
        return skip("event-not-push")
    if run.get("head_branch") != TARGET_BRANCH:
        return skip("run-branch-not-nightly-next")
    if str(run.get("head_sha") or "").lower() != args.sha.lower():
        return skip("run-sha-mismatch")
    if str(run.get("run_attempt")) != "1":
        return skip("run-attempt-not-1")
    if run.get("status") != "completed" or run.get("conclusion") != "failure":
        return skip("run-not-completed-failure")

    if not has_unexpired_sealed_artifact(args.repo, args.run_id):
        return skip("no-sealed-checkpoint-artifact")

    jobs_payload = gh_api_json(f"repos/{args.repo}/actions/runs/{args.run_id}/attempts/1/jobs?per_page=100")
    one_jobs = [job for job in (jobs_payload.get("jobs") or []) if job.get("name") == TARGET_JOB_NAME]
    if not one_jobs or one_jobs[0].get("conclusion") != "failure":
        return skip("nightly-next-one-did-not-fail")

    ref_payload = gh_api_json(f"repos/{args.repo}/git/ref/heads/{TARGET_BRANCH}")
    head_sha = str(((ref_payload.get("object") or {}).get("sha")) or "")
    if head_sha.lower() != args.sha.lower():
        return skip("nightly-next-head-moved")

    runs_payload = gh_api_json(
        f"repos/{args.repo}/actions/workflows/nightly.yml/runs?branch={TARGET_BRANCH}&head_sha={args.sha}&per_page=20"
    )
    run_id_int = int(args.run_id)
    for other in runs_payload.get("workflow_runs") or []:
        if other.get("id") == run_id_int:
            continue
        if other.get("conclusion") == "success":
            return skip("sha-already-succeeded")
        if other.get("status") in ACTIVE_STATUSES:
            return skip("sha-already-building")

    if not args.dry_run:
        gh_api_json(f"repos/{args.repo}/actions/runs/{args.run_id}/rerun-failed-jobs", method="POST")

    print(
        f"reran failed jobs for run {args.run_id} ({args.sha[:12]}) to resume from "
        f"{artifact_name(args.run_id)}"
    )
    write_output({"reran": "true", "reason": "ok"})
    write_summary(
        f"Reran failed jobs for `nightly-next` push run `{args.run_id}` (`{args.sha[:12]}`) "
        f"to resume from sealed checkpoint `{artifact_name(args.run_id)}`."
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p_rer = sub.add_parser("rerun")
    p_rer.add_argument("--repo", required=True)
    p_rer.add_argument("--run-id", required=True)
    p_rer.add_argument("--attempt", required=True)
    p_rer.add_argument("--sha", required=True)
    p_rer.add_argument("--branch", required=True)
    p_rer.add_argument("--source-repo", required=True)
    p_rer.add_argument("--dry-run", action="store_true")
    p_rer.set_defaults(func=cmd_rerun)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
