#!/usr/bin/env python3
"""Whether a feat-cmux-next push run of backend.yml has anything to prove (hq#44000, hosted#1677).

    backend_push_scope.py --workflow .github/workflows/backend.yml --repo OWNER/REPO --before SHA --sha SHA --run-id ID

backend.yml's `push.paths` list what its push jobs build from, journey-staging's cmux-tui and Ghostty sources and the
deploy jobs' scripts among them. Before they were listed, cmux#69482 fixed the journey's acpmux compile in cmux-tui at
11-30 09:17Z and nothing re-ran the red staging journey until an unrelated backend push at 11:52Z, so production stayed
held about 2.5 h longer. Listed, those paths start a run on about 480 feat-cmux-next commits a day that change none of
the Worker's inputs (3,349 of 11,115 over 11-24..12-01, against 328 that do).

That run proves something only when the previous one was red: then the new journey or deploy input may be the fix.
When the push changes no path of `pull_request.paths` (the Worker's inputs, the list the shards' tree key hashes) and
the newest finished push run (not one a newer push replaced) is green, there is nothing new to prove: it prints
`run=false` and the tests, the deploys and the journey skip. Any other case, or any error reading either, prints
`run=true` (fail open: a red stays visible).

Test: tests/test_ci_backend_push_scope.py.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import paths_tree_key  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

COMPARE_FILE_CAP = 300  # the compare API lists at most this many files; a longer list may hide a Worker input


def admitted(path: str, patterns: list[str]) -> bool:
    """Whether `path` matches one of `paths` patterns of the forms paths_tree_key reads (`dir/**` or an exact path)."""
    for pattern in patterns:
        spec = paths_tree_key.pathspec(pattern)
        if spec is None:
            return True  # a pattern this reader does not map: count every file as a Worker input
        if path == spec or path.startswith(spec + "/"):
            return True
    return False


def decide(files: list[str] | None, worker_patterns: list[str] | None, last_conclusion: str | None) -> tuple[bool, str]:
    """(run, why). `files`: the push's changed paths (None: unknown). `last_conclusion`: the newest finished push
    run's conclusion (None: unknown)."""
    if files is None or worker_patterns is None:
        return True, "the push's files or the Worker's input list could not be read"
    if not files or len(files) >= COMPARE_FILE_CAP:
        return True, f"the push lists {len(files)} files; not provably journey-only"
    worker = [f for f in files if admitted(f, worker_patterns)]
    if worker:
        return True, f"the push changes a Worker input ({worker[0]})"
    if last_conclusion != "success":
        return True, f"no Worker input changed, and the previous push run is {last_conclusion or 'unknown'}: this run may be its fix"
    return False, "no Worker input changed, and the previous push run is green: nothing new to prove"


def gh_json(endpoint: str) -> object:
    done = run_bounded(["gh", "api", endpoint], capture_output=True, text=True, timeout=60, check=True)
    return json.loads(done.stdout)


def changed_files(repo: str, before: str, sha: str) -> list[str] | None:
    if not before or set(before) == {"0"}:
        return None
    try:
        data = gh_json(f"repos/{repo}/compare/{before}...{sha}")
    except (subprocess.SubprocessError, OSError, ValueError):
        return None
    files = data.get("files") if isinstance(data, dict) else None
    if not isinstance(files, list):
        return None
    return [f.get("filename", "") for f in files if isinstance(f, dict)]


def last_push_conclusion(repo: str, run_id: str) -> str | None:
    """The newest finished feat-cmux-next push run of backend.yml other than this one; a run a newer push replaced
    (cancelled or skipped) proves nothing either way and is passed over."""
    try:
        data = gh_json(f"repos/{repo}/actions/workflows/backend.yml/runs?branch=feat-cmux-next&event=push&status=completed&per_page=20")
    except (subprocess.SubprocessError, OSError, ValueError):
        return None
    for run in (data.get("workflow_runs") or []) if isinstance(data, dict) else []:
        if str(run.get("id")) == str(run_id) or run.get("conclusion") in ("cancelled", "skipped"):
            continue
        return run.get("conclusion")
    return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--workflow", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--before", default="")
    parser.add_argument("--sha", required=True)
    parser.add_argument("--run-id", default="")
    args = parser.parse_args(argv)
    try:
        patterns = paths_tree_key.pull_request_paths(Path(args.workflow).read_text())
    except OSError:
        patterns = None
    if patterns is not None and args.before and set(args.before) != {"0"}:
        with ThreadPoolExecutor(max_workers=2) as pool:
            files_fut = pool.submit(changed_files, args.repo, args.before, args.sha)
            last_fut = pool.submit(last_push_conclusion, args.repo, args.run_id)
            files = files_fut.result()
            last = last_fut.result() if files is not None else None
    else:
        files = changed_files(args.repo, args.before, args.sha)
        last = last_push_conclusion(args.repo, args.run_id) if files is not None and patterns is not None else None
    run, why = decide(files, patterns, last)
    print(f"backend push scope: {why}", file=sys.stderr)
    print(f"run={'true' if run else 'false'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
