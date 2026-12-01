#!/usr/bin/env python3
"""Name a pull request that merged into feat-cmux-next before its compile gates were green.

feat-cmux-next has no required status checks (its ruleset holds only deletion and non_fast_forward), so the
merge button does not wait for cmux-next-fast-gates.yml's compile jobs. cmux#69330 merged at 05:50:14Z on
2026-11-30, 40 s after its `compile (changed cmux-tui crates)` started on the head merged with the base
(run 46362082838, job 141659536478). That compile failed at 06:10:01Z: cmux#69224 (04:21Z) had removed
`LaunchEndpoint::harness`, `byo_endpoint::Kind::harness` and `Service::token`, which #69330 newly called. The
base stopped compiling for about 3.5 h, an unowned red, until cmux#69482 restored them.

This runs on each merge (.github/workflows/cmux-next-merged-before-compile.yml) and reads the head's check
runs. A compile job that was red when the merge happened, or still queued or running then, is a merge that
did not wait for its gate. The job then waits for those compiles to finish (MERGED_COMPILE_WAIT_S). When one
ended red, it comments on the pull request with the failed job, the author and the merger, so the base red
has an owner within minutes, and exits 1 so the run is red too. A compile that ends green says nothing.

Everything that decides is a pure function over check-run JSON (`late_compiles`, `still_running`,
`comment_body`); `main` only fetches and posts.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from typing import Any, Iterable, Mapping

# cmux-next-fast-gates.yml's compile jobs (check-run names carry no workflow prefix).
COMPILE = re.compile(r"^compile \(")
RED = {"failure", "timed_out", "cancelled", "action_required", "startup_failure"}
MARKER = "<!-- cmux-next-merged-before-compile -->"


def newest_by_name(runs: Iterable[Mapping[str, Any]]) -> dict[str, Mapping[str, Any]]:
    """The newest run of each compile check (a rerun replaces the attempt before it)."""
    out: dict[str, Mapping[str, Any]] = {}
    for run in runs:
        name = str(run.get("name") or "")
        if not COMPILE.match(name):
            continue
        key = (str(run.get("started_at") or ""), int(run.get("id") or 0))
        old = out.get(name)
        if old is None or key > (str(old.get("started_at") or ""), int(old.get("id") or 0)):
            out[name] = run
    return out


def late_compiles(runs: Iterable[Mapping[str, Any]], merged_at: str) -> dict[str, str]:
    """Compile checks that were not green when the pull request merged: name -> "red" or "running".

    ISO-8601 UTC timestamps from GitHub compare as strings. A run that completed after the merge was still
    running at it, whatever it concluded later. Success, skipped and neutral before the merge are fine."""
    late: dict[str, str] = {}
    for name, run in newest_by_name(runs).items():
        done = str(run.get("completed_at") or "")
        if run.get("status") != "completed" or not done or done > merged_at:
            late[name] = "running"
        elif run.get("conclusion") in RED:
            late[name] = "red"
    return late


def still_running(runs: Iterable[Mapping[str, Any]], names: Iterable[str]) -> list[str]:
    newest = newest_by_name(runs)
    return sorted(n for n in names if n in newest and newest[n].get("status") != "completed")


def ended_red(runs: Iterable[Mapping[str, Any]], names: Iterable[str]) -> dict[str, str]:
    """Of NAMES, the compiles whose newest run ended red: name -> its job URL."""
    newest = newest_by_name(runs)
    return {n: str(newest[n].get("html_url") or "") for n in sorted(names)
            if n in newest and newest[n].get("status") == "completed" and newest[n].get("conclusion") in RED}


def comment_body(number: int, merged_at: str, author: str, merger: str, late: Mapping[str, str],
                 red: Mapping[str, str]) -> str:
    people = " ".join(f"@{p}" for p in dict.fromkeys(x for x in (author, merger) if x))
    lines = [MARKER, f"{people}: #{number} merged into feat-cmux-next at {merged_at} before its compile gate was "
             "green, and that compile failed on this pull request merged with the base:", ""]
    for name, url in red.items():
        when = "red before the merge" if late.get(name) == "red" else "still running at the merge"
        lines.append(f"- `{name}` ({when}): {url}" if url else f"- `{name}` ({when})")
    lines += ["", "feat-cmux-next most likely does not compile now. Fix it forward or revert this merge now. "
              "feat-cmux-next has no required checks, so the merge button does not wait for these jobs: "
              "wait for them to finish before merging (scripts/ci/merged_before_compile.py)."]
    return "\n".join(lines)


def gh_json(*args: str) -> Any:
    done = subprocess.run(["gh", "api", *args], capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise RuntimeError(f"gh api {' '.join(args)}: {done.stderr.strip()[:300]}")
    return json.loads(done.stdout or "null")


def check_runs(repo: str, sha: str) -> list[Mapping[str, Any]]:
    pages = gh_json(f"repos/{repo}/commits/{sha}/check-runs?per_page=100", "--paginate", "--slurp")
    return [run for page in pages or [] for run in (page or {}).get("check_runs", [])]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--event", required=True, help="the pull_request event JSON ($GITHUB_EVENT_PATH)")
    ap.add_argument("--repo", required=True)
    ap.add_argument("--wait-s", type=int, default=int(os.environ.get("MERGED_COMPILE_WAIT_S", "2700")))
    ap.add_argument("--poll-s", type=int, default=60)
    a = ap.parse_args(argv)
    with open(a.event, encoding="utf-8") as fh:
        pr = json.load(fh)["pull_request"]
    if not pr.get("merged"):
        print("not merged: nothing to check")
        return 0
    number, sha, merged_at = int(pr["number"]), pr["head"]["sha"], str(pr["merged_at"])
    late = late_compiles(check_runs(a.repo, sha), merged_at)
    if not late:
        print(f"#{number}: every compile gate was green or skipped at the merge ({merged_at})")
        return 0
    print(f"#{number} merged at {merged_at} with compile gates not green: {late}")
    deadline = time.monotonic() + a.wait_s
    runs = check_runs(a.repo, sha)
    while still_running(runs, late) and time.monotonic() < deadline:
        time.sleep(a.poll_s)
        runs = check_runs(a.repo, sha)
    red = ended_red(runs, late)
    if not red:
        left = still_running(runs, late)
        print(f"#{number}: the late compiles ended green" + (f" or are still running: {left}" if left else ""))
        return 0
    body = comment_body(number, merged_at, pr["user"]["login"], (pr.get("merged_by") or {}).get("login", ""),
                        late, red)
    print(body)
    gh_json(f"repos/{a.repo}/issues/{number}/comments", "-X", "POST", "-f", f"body={body}")
    print(f"::error title=Merged before its compile was green::#{number}: {', '.join(red)} failed after the merge")
    return 1


if __name__ == "__main__":
    sys.exit(main())
