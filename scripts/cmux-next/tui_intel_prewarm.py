#!/usr/bin/env python3
"""Asynchronous, coalesced x86_64-apple-darwin companion pre-warm helper for feat-cmux-next.

Checks whether a feat-cmux-next commit's cmux-tui tree already has its arm64/Linux
publication (``completion.json``) and whether its Intel universal companion marker
(``universal.json``) is already published in R2.

Decision matrix:
- ``already_warm``: ``tree/<key>/universal.json`` is already valid -> exit 0 (no dispatch).
- ``arm64_not_ready``: ``tree/<key>/completion.json`` is missing -> exit 0 (wait for the
  arm64/Linux push publication so the Intel warm run takes the ``x86_64-only`` fast path).
- ``already_running``: an active ``workflow_dispatch`` run of ``cmux-tui-artifacts.yml`` is
  already warming this exact commit -> exit 0 (avoid duplicate dispatches).
- ``dispatched``: dispatches ``cmux-tui-artifacts.yml`` on ``feat-cmux-next`` with
  ``include_intel=true`` and ``daemon_tests=false`` so ``rc/*`` cuts find 20/20 ARM+Intel
  TUI companions already in R2 at ``t = 0 s``.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any, Callable

DEFAULT_BASE_URL = "https://files.cmux.com"
DEFAULT_REPO = "manaflow-ai/cmux"
DEFAULT_REF = "feat-cmux-next"
WORKFLOW_FILE = "cmux-tui-artifacts.yml"
HEX40 = re.compile(r"[0-9a-f]{40}")
HEX64 = re.compile(r"[0-9a-f]{64}")

ARM64_COMPLETION_REQUIRED = (
    "cmux-tui-aarch64-apple-darwin",
    "cmux-tui-app-host-aarch64-apple-darwin",
    "cmux-tui-cloud-server-aarch64-apple-darwin",
)

FetchJson = Callable[[str], dict[str, Any] | None]


def _is_hex40(value: Any) -> bool:
    return isinstance(value, str) and bool(HEX40.fullmatch(value))


def _is_hex64(value: Any) -> bool:
    return isinstance(value, str) and bool(HEX64.fullmatch(value))


def curl_json(url: str) -> dict[str, Any] | None:
    proc = subprocess.run(
        [
            "curl",
            "--fail",
            "--silent",
            "--show-error",
            "--connect-timeout",
            "5",
            "--max-time",
            "15",
            url,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        parsed = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    return parsed if isinstance(parsed, dict) else None


def is_arm64_tree_ready(tree_key: str, *, base_url: str, run_id: str, fetch: FetchJson = curl_json) -> bool:
    base = f"{base_url.rstrip('/')}/cmux-tui/tree/{tree_key}"
    source = fetch(f"{base}/source.json?prewarm={run_id}")
    completion = fetch(f"{base}/completion.json?prewarm={run_id}")
    if not isinstance(source, dict) or not isinstance(completion, dict):
        return False
    if source.get("key") != tree_key or completion.get("key") != tree_key:
        return False
    binaries = completion.get("binaries")
    if not isinstance(binaries, dict):
        return False
    return all(_is_hex64(binaries.get(name)) for name in ARM64_COMPLETION_REQUIRED)


def is_universal_warm(tree_key: str, *, base_url: str, run_id: str, fetch: FetchJson = curl_json) -> bool:
    base = f"{base_url.rstrip('/')}/cmux-tui/tree/{tree_key}"
    doc = fetch(f"{base}/universal.json?prewarm={run_id}")
    if not isinstance(doc, dict):
        return False
    return doc.get("key") == tree_key and _is_hex40(doc.get("commit"))


def has_active_intel_dispatch(repo: str, ref: str, sha: str) -> bool:
    """Best-effort check for an already active workflow_dispatch run on the exact same SHA."""
    if not os.environ.get("GH_TOKEN"):
        return False
    proc = subprocess.run(
        [
            "gh",
            "api",
            f"repos/{repo}/actions/workflows/{WORKFLOW_FILE}/runs?event=workflow_dispatch&branch={ref}&per_page=10",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        return False
    try:
        runs = json.loads(proc.stdout).get("workflow_runs") or []
    except (ValueError, AttributeError):
        return False
    for run in runs:
        if not isinstance(run, dict):
            continue
        if run.get("status") in ("queued", "in_progress", "pending", "waiting") and run.get("head_sha") == sha:
            return True
    return False


@dataclass(frozen=True)
class PrewarmDecision:
    status: str  # already_warm | arm64_not_ready | already_running | dispatch | dispatched
    tree_key: str
    sha: str
    reason: str
    dispatched: bool = False


def decide_prewarm(
    *,
    tree_key: str,
    sha: str,
    base_url: str = DEFAULT_BASE_URL,
    run_id: str = "0",
    fetch: FetchJson = curl_json,
    active_dispatch_check: Callable[[], bool] | None = None,
) -> PrewarmDecision:
    if is_universal_warm(tree_key, base_url=base_url, run_id=run_id, fetch=fetch):
        return PrewarmDecision(
            status="already_warm",
            tree_key=tree_key,
            sha=sha,
            reason=f"tree {tree_key} already has universal.json published in R2",
            dispatched=False,
        )
    if not is_arm64_tree_ready(tree_key, base_url=base_url, run_id=run_id, fetch=fetch):
        return PrewarmDecision(
            status="arm64_not_ready",
            tree_key=tree_key,
            sha=sha,
            reason=f"tree {tree_key} arm64/Linux completion.json is not published yet; deferring Intel pre-warm",
            dispatched=False,
        )
    if active_dispatch_check is not None and active_dispatch_check():
        return PrewarmDecision(
            status="already_running",
            tree_key=tree_key,
            sha=sha,
            reason=f"active workflow_dispatch for {sha[:12]} is already warming tree {tree_key}",
            dispatched=False,
        )
    return PrewarmDecision(
        status="dispatch",
        tree_key=tree_key,
        sha=sha,
        reason=f"tree {tree_key} has arm64/Linux published and lacks universal.json; dispatching x86_64-only pre-warm",
        dispatched=False,
    )


def dispatch_intel_prewarm(repo: str, ref: str) -> str:
    env = dict(os.environ)
    if env.get("DISPATCH_TOKEN"):
        env["GH_TOKEN"] = env["DISPATCH_TOKEN"]
    cmd = [
        "gh",
        "workflow",
        "run",
        WORKFLOW_FILE,
        "-R",
        repo,
        "--ref",
        ref,
        "-f",
        "daemon_tests=false",
        "-f",
        "include_intel=true",
    ]
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"gh workflow run failed (exit {proc.returncode}): {proc.stderr.strip() or proc.stdout.strip()}")
    return proc.stdout.strip()


def resolve_tree_key(repo_root: Path, sha: str) -> str:
    proc = subprocess.run(
        [sys.executable, str(repo_root / "scripts" / "ci" / "cmux_tui_tree_key.py"), sha],
        capture_output=True,
        text=True,
        check=True,
    )
    key = proc.stdout.strip()
    if not _is_hex40(key):
        raise RuntimeError(f"unexpected tree key {key!r} for {sha}")
    return key


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", DEFAULT_REPO))
    parser.add_argument("--ref", default=DEFAULT_REF)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--tree-key", default="")
    parser.add_argument("--base-url", default=os.environ.get("CMUX_TUI_BASE_URL", DEFAULT_BASE_URL))
    parser.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", "0"))
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args(argv)

    tree_key = args.tree_key or resolve_tree_key(args.repo_root, args.sha)
    decision = decide_prewarm(
        tree_key=tree_key,
        sha=args.sha,
        base_url=args.base_url,
        run_id=args.run_id,
        active_dispatch_check=lambda: has_active_intel_dispatch(args.repo, args.ref, args.sha),
    )

    dispatch_out = ""
    if decision.status == "dispatch" and not args.dry_run:
        dispatch_out = dispatch_intel_prewarm(args.repo, args.ref)
        decision = PrewarmDecision(
            status="dispatched",
            tree_key=decision.tree_key,
            sha=decision.sha,
            reason=decision.reason,
            dispatched=True,
        )

    payload = {
        "status": decision.status,
        "tree_key": decision.tree_key,
        "sha": decision.sha,
        "reason": decision.reason,
        "dispatched": decision.dispatched,
        "dispatch_output": dispatch_out,
    }
    if args.as_json:
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        print(f"intel-prewarm [{decision.status}] sha={decision.sha[:12]} key={decision.tree_key}: {decision.reason}")
        if dispatch_out:
            print(dispatch_out)

    gh_output = os.environ.get("GITHUB_OUTPUT")
    if gh_output:
        with open(gh_output, "a", encoding="utf-8") as fh:
            fh.write(f"status={decision.status}\n")
            fh.write(f"tree_key={decision.tree_key}\n")
            fh.write(f"dispatched={'true' if decision.dispatched else 'false'}\n")
    gh_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if gh_summary:
        with open(gh_summary, "a", encoding="utf-8") as fh:
            fh.write(
                f"### Async Intel (`x86_64-apple-darwin`) TUI Companion Pre-Warm\n\n"
                f"- **Status:** `{decision.status}`\n"
                f"- **Commit:** `{decision.sha[:12]}`\n"
                f"- **Tree key:** `{decision.tree_key}`\n"
                f"- **Detail:** {decision.reason}\n\n"
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
