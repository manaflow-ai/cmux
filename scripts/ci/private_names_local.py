#!/usr/bin/env python3
"""Run cmuxterm-hq's private_names.py check-pr with the pull request's file contents read from a local git
object store instead of one REST `contents` read per changed file.

usage: private_names_local.py CHECKER.py GIT_DIR HEAD_SHA OWNER/REPO N

private-names.yml fetches the head commit over git (not the REST API, so it costs no REST quota) into GIT_DIR.
The checker's `get(path, token, raw)` hook is wrapped here: a `contents/PATH?ref=HEAD_SHA` raw read is answered
from `git cat-file`, everything else (the pull request's file list, its patches) goes to the checker's own
retrying `_get`. A blob git does not have falls back to the REST read, so the check never gets weaker. Reads
that went to REST are counted and printed (`private-names: REST reads: N, from git: M`), so the cost shows in the log.

Same-head supersede (2026-12-14): one commit's private-names ran 3-4 times, the opened or synchronize event and then
a CI bot's and a review bot's body edits seconds later, each an `edited` event with changes.body, so each a run. Each
run checks the title and body its own event delivered, and the required-check rollup takes the newest run of the name.
So a run whose event's title, body or base no longer match the pull request's live ones at the same head is already
decided by a newer run (every such edit fires `edited`, and the job's `if` admits it): it ends green at once, without
the files page, the blob fetch or the checker. No cancel: a cancelled check reads as a red on the head (#76115). A
rerun (its payload frozen at the first event, so the checker reads live), a moved head or an unreadable live read
checks as before.
"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import urllib.parse
from pathlib import Path
import os  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

REST_READS = 0
GIT_READS = 0


def load(path: str):
    spec = importlib.util.spec_from_file_location("private_names", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def promisor_remote(git_dir: str) -> str:
    """The remote the head commit came from (private-names.yml names it pr-head, so the pool's git shim leaves it
    shallow and blobless); origin when none is marked."""
    try:
        rows = run_bounded(["git", "-C", git_dir, "config", "--get-regexp", r"^remote\..*\.promisor$"],
                              capture_output=True, text=True, timeout=30, check=False).stdout.split("\n")
    except (subprocess.SubprocessError, OSError):
        return "origin"
    for row in rows:
        key, _, value = row.partition(" ")
        if value.strip().lower() in ("true", "yes", "on", "1") and key.startswith("remote.") and key.endswith(".promisor"):
            return key[len("remote."):-len(".promisor")]
    return "origin"


def prefetch(git_dir: str, sha: str, paths: list[str]) -> None:
    """One batched blob fetch for every changed path (a promisor clone would fetch them one by one)."""
    if not paths:
        return
    try:
        tree = run_bounded(["git", "-C", git_dir, "ls-tree", "-r", "-z", "--format=%(objecttype) %(objectname)\t%(path)",
                               sha, "--", *paths], capture_output=True, text=True, timeout=120, check=True).stdout
    except (subprocess.SubprocessError, OSError):
        return
    oids = [row.split("\t", 1)[0].split(" ")[1] for row in tree.split("\0") if row.startswith("blob ")]
    if not oids:
        return
    run_bounded(["git", "-C", git_dir, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "--quiet", "--no-tags",
                    "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none", "--stdin",
                    promisor_remote(git_dir)],
                   input="\n".join(oids) + "\n", text=True, capture_output=True, timeout=300, check=False)


def local_blob(git_dir: str, sha: str, path: str) -> bytes | None:
    try:
        done = run_bounded(["git", "-C", git_dir, "cat-file", "blob", f"{sha}:{path}"], capture_output=True,
                              timeout=60, check=True)
    except (subprocess.SubprocessError, OSError):
        return None
    return done.stdout


SUPERSEDE_FIELDS = (("title",), ("body",), ("base", "ref"))


def _field(pr: dict, path: tuple[str, ...]):
    value = pr
    for key in path:
        value = value.get(key) if isinstance(value, dict) else None
    return value or ""


def superseded(event_pr: object, live_pr: object) -> str | None:
    """Why this run's answer is already a newer run's (same head, its title, body or base edited since), or None."""
    if not isinstance(event_pr, dict) or not isinstance(live_pr, dict):
        return None
    sha = (event_pr.get("head") or {}).get("sha")
    if not sha or (live_pr.get("head") or {}).get("sha") != sha:
        return None
    moved = [".".join(p) for p in SUPERSEDE_FIELDS if _field(event_pr, p) != _field(live_pr, p)]
    if not moved:
        return None
    return (f"the pull request's {', '.join(moved)} changed after this run's event at the same head {sha[:12]}; "
            "the newer edit's run checks it and decides this check")


def main(argv: list[str]) -> int:
    global REST_READS, GIT_READS
    if len(argv) != 5:
        print(__doc__.split("\n\n")[0], file=sys.stderr)
        return 2
    checker, git_dir, sha, repo, number = argv
    pn = load(checker)
    real_get = pn._get

    def get(path: str, token: str, raw: bool = False, **kwargs):
        global REST_READS, GIT_READS
        parsed = urllib.parse.urlsplit(path)
        marker = "/contents/"
        if raw and marker in parsed.path and urllib.parse.parse_qs(parsed.query).get("ref") == [sha]:
            blob = local_blob(git_dir, sha, urllib.parse.unquote(parsed.path.split(marker, 1)[1]))
            if blob is not None:
                GIT_READS += 1
                return blob
        REST_READS += 1
        result = real_get(path, token, raw, **kwargs)
        if parsed.path.endswith(f"/pulls/{number}/files") and isinstance(result, list):
            prefetch(git_dir, sha, [f["filename"] for f in result if f.get("status") != "removed"])
        return result

    event = pn.event_pull_request(int(number)) if hasattr(pn, "event_pull_request") else None
    if event is not None:
        token = " ".join([os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""]
                         + os.environ.get("PR_READ_TOKENS", "").split())
        REST_READS += 1
        try:
            live = real_get(f"/repos/{repo}/pulls/{number}", token)
        except Exception:  # noqa: BLE001  (an unreadable live read checks as before)
            live = None
        why = superseded(event, live)
        if why:
            print(f"private-names: superseded, not checked: {why}")
            print(f"private-names: REST reads: {REST_READS}, from git: {GIT_READS}")
            return 0
    pn._get = get
    code = pn.main(["check-pr", repo, number])
    print(f"private-names: REST reads: {REST_READS}, from git: {GIT_READS}")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
