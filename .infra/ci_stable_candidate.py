#!/usr/bin/env python3
"""Find the newest main commit with complete guard proof for ci-stable recovery.

The normal guard job promotes directly. This read-only selector repairs missed
promotions independently of a newer pending/red main tip. The caller still uses
publish_stable.py move and its public scan and forward-only update.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

WORKFLOW = ".github/workflows/cmux-guards.yml"
SHA = re.compile(r"[0-9a-f]{40}")
SHARD_COUNTS = (3, 6)  # 3 current; 6 kept for in-flight historical runs during transition
REQUIRED_BY_SHARDS = {
    count: {"resolve-product", "guards", *(f"guards shard {n} of {count}" for n in range(1, count + 1))}
    for count in SHARD_COUNTS
}
EXPECTED_BY_SHARDS = {
    count: req | {"public-scan", "advance-ci-stable"}
    for count, req in REQUIRED_BY_SHARDS.items()
}
REQUIRED = REQUIRED_BY_SHARDS[3]
EXPECTED = EXPECTED_BY_SHARDS[3]
MAX_PAGES = 3
MAX_PROBES = 20
MAX_CANDIDATES = 3
SUCCESS_PROBES = 4


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), *args], check=True,
                          capture_output=True, text=True, timeout=30).stdout.strip()


def main_candidates(repo, stable):
    # The caller checks out main, not the triggering run's revision. Refuse a
    # stale/diverged checkout rather than guessing ancestry or forcing a ref.
    git(repo, "merge-base", "--is-ancestor", stable, "HEAD")
    return git(repo, "rev-list", "--first-parent", "--max-count=1000", f"{stable}..HEAD").splitlines()


def eligible(run, repo):
    return (run.get("path") == WORKFLOW and run.get("head_branch") == "main"
            and run.get("event") in {"push", "schedule"}
            and run.get("status") == "completed" and run.get("conclusion") in {"success", "failure"}
            and (run.get("repository") or {}).get("full_name") == repo
            and (run.get("head_repository") or {}).get("full_name") == repo
            and SHA.fullmatch(str(run.get("head_sha", ""))) is not None
            and type(run.get("id")) is int and type(run.get("run_attempt")) is int)


def guarded(run, document):
    jobs = document.get("jobs", [])
    # Fail-closed on changed job inventory, partial pages, partial reruns, missing jobs or mismatched commit proof.
    if document.get("total_count") != len(jobs):
        return False
    by_name = {job.get("name"): job for job in jobs}
    if len(by_name) != len(jobs):
        return False
    names = set(by_name)
    matched = next((count for count, expected in EXPECTED_BY_SHARDS.items() if names == expected), None)
    if matched is None:
        return False
    if any(job.get("head_sha") != run["head_sha"] or job.get("run_id") != run["id"]
           or job.get("run_attempt") != run["run_attempt"] or job.get("status") != "completed"
           for job in jobs):
        return False
    return (all(by_name[name].get("conclusion") == "success" for name in REQUIRED_BY_SHARDS[matched])
            and by_name["public-scan"].get("conclusion") in {"success", "skipped"}
            and by_name["advance-ci-stable"].get("conclusion") in {"success", "failure", "skipped"})


def select(repo, ordered, runs, read_jobs):
    rank = {sha: i for i, sha in enumerate(ordered)}
    unique = {(r["id"], r["run_attempt"]): r for r in runs
              if eligible(r, repo) and r["head_sha"] in rank}
    candidates = sorted(unique.values(), key=lambda r: (rank[r["head_sha"]], -r["id"], -r["run_attempt"]))
    found = {}
    probed = set()
    unavailable = []

    def probe(run):
        key = (run["id"], run["run_attempt"])
        probed.add(key)
        try:
            jobs = read_jobs(run["id"])
        except (TimeoutError, ConnectionError, urllib.error.URLError) as error:
            if isinstance(error, urllib.error.HTTPError) and error.code < 500:
                raise
            unavailable.append(run["id"])
            print(f"::warning::Incomplete job read for run {run['id']} ({type(error).__name__})")
            return False
        if guarded(run, jobs):
            found.setdefault(run["head_sha"], run["id"])
            return True
        return False

    # A long red streak must not hide a fully successful earlier run behind
    # the job-probe cap. Reserve a small portion for successful runs first.
    anchor = None
    for run in [r for r in candidates if r["conclusion"] == "success"][:SUCCESS_PROBES]:
        if probe(run):
            anchor = run["head_sha"]
            break
    for run in candidates:
        if len(probed) >= MAX_PROBES or len(found) >= MAX_CANDIDATES:
            break
        if anchor is not None and rank[run["head_sha"]] >= rank[anchor]:
            break
        if (run["id"], run["run_attempt"]) not in probed:
            probe(run)
    if unavailable and not found:
        raise RuntimeError(f"ci-stable selection incomplete, unavailable job lists: {unavailable}")
    return sorted(found.items(), key=lambda item: rank[item[0]])


def api(repo, path):
    request = urllib.request.Request(f"https://api.github.com/repos/{repo}/{path}", headers={
        "Authorization": f"Bearer {os.environ['GITHUB_TOKEN']}", "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28"})
    with urllib.request.urlopen(request, timeout=15) as response:
        return json.load(response)


def write_candidates(output, candidates):
    for index, (sha, _) in enumerate(candidates):
        output.write(f"sha{index}={sha}\n")
    output.write("shas=" + " ".join(sha for sha, _ in candidates) + "\n")


def main():
    repo = os.environ["GITHUB_REPOSITORY"]
    stable = api(repo, "git/ref/heads/ci-stable")["object"]["sha"]
    if not SHA.fullmatch(stable):
        raise ValueError("invalid current stable commit")
    ordered = main_candidates(Path.cwd(), stable)
    if not ordered:
        print("ci-stable is current")
        return 0
    runs = []
    # Query successful runs separately so a burst of failures cannot push a
    # known-green main commit off every completed-run listing page.
    for status in ("success", "completed"):
        for page in range(1, MAX_PAGES + 1):
            batch = api(repo, f"actions/workflows/cmux-guards.yml/runs?branch=main&status={status}&per_page=100&page={page}")["workflow_runs"]
            runs.extend(batch)
            if len(batch) < 100:
                break
    candidates = select(repo, ordered, runs, lambda rid: api(repo, f"actions/runs/{rid}/jobs?filter=latest&per_page=100"))
    if not candidates:
        print(f"ci-stable holds at {stable[:12]}: no newer complete guard proof in bounded search ({len(ordered)} main commits, {len(runs)} runs)")
        return 0
    for sha, run_id in candidates:
        print(f"ci-stable recovery candidate {sha} from guard run {run_id}")
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
        write_candidates(output, candidates)
    return 0


if __name__ == "__main__":
    sys.exit(main())
