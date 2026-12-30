#!/usr/bin/env python3
"""Confirm the resolved NEXT build source is current in every required appcast.

With --or-ancestor, a source that is an ancestor of what every required appcast
already offers also counts: publishing it could only put an older commit over a
newer one, so building it is a proven useless build (Leo, 2026-12-09: "we can
always do it if it's proven useless builds")."""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import re
import subprocess

import sys  # noqa: E402

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from nightly_version import Refused, SOURCE, published_source  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402


def local_ancestor(sha, published, repo):
    """Only a positive exact-object proof from the trusted local mirror counts."""
    if repo != "manaflow-ai/cmux":
        return False
    candidates = (
        Path("/var/lib/cmux-git/cmux.git"),
        Path(os.environ.get("GLAEDA_GIT_MIRROR_DIR", "/Users/Shared/cmux-build-fleet/git")) / "cmux.git",
    )
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_NO_LAZY_FETCH="1", GIT_GRAFT_FILE=os.devnull,
               GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    for mirror in candidates:
        if not mirror.is_dir():
            continue
        try:
            result = run_bounded(
                ["git", "--no-replace-objects", "-c", f"safe.directory={mirror}", f"--git-dir={mirror}",
                 "merge-base", "--is-ancestor", sha, published],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3, env=env,
            )
        except (OSError, subprocess.SubprocessError):
            continue
        if result.returncode == 0:
            return True
    return False


def is_ancestor(sha, published, *, run=subprocess.run):
    """True only when exact Git ancestry proves `sha` is strictly behind `published`.

    compare/{published}...{sha} reports "behind" when sha is an ancestor of
    published. Any read failure, a diverged history or a missing token is no
    proof, so the caller builds."""
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if not (SOURCE.fullmatch(sha) and SOURCE.fullmatch(published)) or sha == published:
        return False
    if local_ancestor(sha, published, repo):
        return True
    if not (os.environ.get("GH_TOKEN") and re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo)):
        return False
    try:
        result = run(
            ["gh", "api", f"repos/{repo}/compare/{published}...{sha}?per_page=1",
             "--jq", "{status: .status, behind_by: .behind_by, ahead_by: .ahead_by}"],
            check=True, capture_output=True, text=True, timeout=20,
            env={**os.environ, "GH_BUDGET_WAIT_MAX_SECONDS": "0"},
        )
        data = json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        return False
    return (
        isinstance(data, dict) and data.get("status") == "behind"
        and data.get("ahead_by") == 0 and isinstance(data.get("behind_by"), int) and data["behind_by"] > 0
    )


def covered(sha, base, feeds, *, or_ancestor=False, ancestor=is_ancestor):
    """"published", "ancestor" or "" (no proof) for `sha` against every feed."""
    feed_list = list(feeds)
    if not feed_list:
        return "published"
    if len(feed_list) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(feed_list))) as pool:
            published_list = [fut.result() for fut in [pool.submit(published_source, f"{base}/{feed}") for feed in feed_list]]
    else:
        published_list = [published_source(f"{base}/{feed_list[0]}")]
    reasons = set()
    to_check = []
    for published in published_list:
        if published == sha:
            reasons.add("published")
        elif or_ancestor and SOURCE.fullmatch(published or ""):
            if published not in to_check:
                to_check.append(published)
        else:
            return ""
    if to_check:
        if len(to_check) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(to_check))) as pool:
                ok_list = [fut.result() for fut in [pool.submit(ancestor, sha, pub) for pub in to_check]]
        else:
            ok_list = [ancestor(sha, to_check[0])]
        if not all(ok_list):
            return ""
        reasons.add("ancestor")
    return "ancestor" if "ancestor" in reasons else "published"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sha")
    parser.add_argument("--or-ancestor", action="store_true",
                        help="also succeed when the source is an ancestor of every feed's published source")
    args = parser.parse_args()
    base = os.environ.get("NIGHTLY_NEXT_FEED_BASE", "").rstrip("/")
    feeds = os.environ.get("NIGHTLY_FEEDS", "").split()
    if not (SOURCE.fullmatch(args.sha) and base and feeds):
        return 1
    try:
        reason = covered(args.sha, base, feeds, or_ancestor=args.or_ancestor)
    except (Refused, ValueError):
        # No proof of publication. The original build or retry can proceed.
        return 1
    if not reason:
        return 1
    if args.or_ancestor:
        print(reason)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
