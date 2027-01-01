#!/usr/bin/env python3
"""Run cmuxterm-hq's private_names.py check-pr with the pull request's file contents read from a local git
object store instead of one REST `contents` read per changed file.

usage: private_names_local.py CHECKER.py GIT_DIR HEAD_SHA OWNER/REPO N

private-names.yml fetches the head commit over git (not the REST API, so it costs no REST quota) into GIT_DIR.
The checker's `get(path, token, raw)` hook is wrapped here: a `contents/PATH?ref=HEAD_SHA` raw read is answered
from `git cat-file`, everything else (the pull request's file list, its patches) goes to the checker's own
retrying `_get`. The file list (GET pulls/N/files) comes from git too, the diff from the merge base of BASE_SHA (env)
and the head (files_from_git). A blob or list git does not have falls back to the REST read, so the check never gets
weaker. Reads
that went to REST are counted and printed (`private-names: REST reads: N, from git: M`), so the cost shows in the log.
"""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
import time
import urllib.parse
from pathlib import Path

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
        rows = subprocess.run(["git", "-C", git_dir, "config", "--get-regexp", r"^remote\..*\.promisor$"],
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
        tree = subprocess.run(["git", "-C", git_dir, "ls-tree", "-r", "-z", "--format=%(objecttype) %(objectname)\t%(path)",
                               sha, "--", *paths], capture_output=True, text=True, timeout=120, check=True).stdout
    except (subprocess.SubprocessError, OSError):
        return
    oids = [row.split("\t", 1)[0].split(" ")[1] for row in tree.split("\0") if row.startswith("blob ")]
    if not oids:
        return
    subprocess.run(["git", "-C", git_dir, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "--quiet", "--no-tags",
                    "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none", "--stdin",
                    promisor_remote(git_dir)],
                   input="\n".join(oids) + "\n", text=True, capture_output=True, timeout=300, check=False)


# The pull request's file list (GET pulls/N/files) was the one REST read left, and the one that failed: every token's
# hourly budget spent, the read waited its 300 s bound, the reset came after it, and the job ended red for a rerun to turn
# green (run 46630106464, 2026-12-01 10:47Z: "403 with token 1 of 3 (retry in 290 s)" on all three). The list now comes
# from git: the merge base of BASE_SHA and the head (deepened until found), its diff, the same fields GitHub gives
# (filename, status, previous_filename, patch). Any git failure returns None and the REST read happens as before.
FILES_GIT_BOUND_S = 150
DEEPEN_STEPS = (50, 400, 2000)
STATUS = {"A": "added", "D": "removed", "M": "modified", "R": "renamed", "C": "copied", "T": "changed"}


def _git(git_dir: str, *args: str, timeout: float = 120, input: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", git_dir, "-c", "core.quotePath=false", *args], capture_output=True, text=True,
                          timeout=max(1.0, timeout), check=False, input=input)


def merge_base(git_dir: str, base: str, head: str, deadline: float) -> str | None:
    """The merge base, deepening the shallow fetch of both commits (commits and trees, no blobs) until it shows."""
    for step in (0, *DEEPEN_STEPS):
        if time.monotonic() >= deadline:
            return None
        if step:
            _git(git_dir, "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--recurse-submodules=no",
                 f"--deepen={step}", "--filter=blob:none", promisor_remote(git_dir), head, base,
                 timeout=deadline - time.monotonic())
        found = _git(git_dir, "merge-base", base, head, timeout=deadline - time.monotonic())
        if found.returncode == 0 and found.stdout.strip():
            return found.stdout.strip()
    return None


def files_from_git(git_dir: str, base: str, head: str, bound_s: float = FILES_GIT_BOUND_S) -> list[dict] | None:
    """GET pulls/N/files from git, or None when git cannot answer it."""
    if not base or not head:
        return None
    deadline = time.monotonic() + bound_s
    try:
        mb = merge_base(git_dir, base, head, deadline)
        if not mb:
            return None
        names = _git(git_dir, "diff", "-M", "-z", "--name-status", "--no-ext-diff", mb, head,
                     timeout=deadline - time.monotonic())
        if names.returncode != 0:
            return None
        parts = names.stdout.split("\0")
        files, i = [], 0
        while i < len(parts) and parts[i]:
            code = parts[i][0]
            if code in "RC":
                old, new = parts[i + 1], parts[i + 2]
                i += 3
            else:
                old = new = parts[i + 1]
                i += 2
            if code not in STATUS:
                return None
            row = {"filename": new, "status": STATUS[code]}
            if code in "RC":
                row["previous_filename"] = old
            files.append((row, old))
        prefetch(git_dir, mb, sorted({old for row, old in files if row["status"] != "added"}))
        prefetch(git_dir, head, [row["filename"] for row, _ in files if row["status"] != "removed"])
        out = []
        for row, old in files:
            paths = [old, row["filename"]] if old != row["filename"] else [old]
            diff = _git(git_dir, "diff", "-M", "-U3", "--no-color", "--no-ext-diff", mb, head, "--", *paths,
                        timeout=deadline - time.monotonic())
            if diff.returncode != 0:
                return None
            at = diff.stdout.find("\n@@")
            if at >= 0:
                row["patch"] = diff.stdout[at + 1:].rstrip("\n")
            # no hunk (binary, a pure rename, a mode change): no patch, as GitHub gives; the checker reads the file
            out.append(row)
        return out
    except (subprocess.SubprocessError, OSError, IndexError):
        return None


def local_blob(git_dir: str, sha: str, path: str) -> bytes | None:
    try:
        done = subprocess.run(["git", "-C", git_dir, "cat-file", "blob", f"{sha}:{path}"], capture_output=True,
                              timeout=60, check=True)
    except (subprocess.SubprocessError, OSError):
        return None
    return done.stdout


def main(argv: list[str]) -> int:
    global REST_READS, GIT_READS
    if len(argv) != 5:
        print(__doc__.split("\n\n")[0], file=sys.stderr)
        return 2
    checker, git_dir, sha, repo, number = argv
    pn = load(checker)
    real_get = pn._get
    listed: list[list[dict] | None] = []  # files_from_git's answer, read once

    def get(path: str, token: str, raw: bool = False, **kwargs):
        global REST_READS, GIT_READS
        parsed = urllib.parse.urlsplit(path)
        marker = "/contents/"
        if raw and marker in parsed.path and urllib.parse.parse_qs(parsed.query).get("ref") == [sha]:
            blob = local_blob(git_dir, sha, urllib.parse.unquote(parsed.path.split(marker, 1)[1]))
            if blob is not None:
                GIT_READS += 1
                return blob
        if parsed.path.endswith(f"/pulls/{number}/files") and not raw:
            if not listed:
                listed.append(files_from_git(git_dir, os.environ.get("BASE_SHA", ""), sha))
            if listed[0] is not None:
                page = re.search(r"(?:^|&)page=(\d+)", parsed.query)
                n = int(page.group(1)) if page else 1
                per = re.search(r"(?:^|&)per_page=(\d+)", parsed.query)
                size = int(per.group(1)) if per else 30
                GIT_READS += 1
                return listed[0][(n - 1) * size:n * size]
        REST_READS += 1
        result = real_get(path, token, raw, **kwargs)
        if parsed.path.endswith(f"/pulls/{number}/files") and isinstance(result, list):
            prefetch(git_dir, sha, [f["filename"] for f in result if f.get("status") != "removed"])
        return result

    pn._get = get
    code = pn.main(["check-pr", repo, number])
    print(f"private-names: REST reads: {REST_READS}, from git: {GIT_READS}")
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
