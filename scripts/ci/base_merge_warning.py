#!/usr/bin/env python3
"""Warn before a base merge cancels a pull request's running CI. It never refuses anything.

Merging feat-cmux-next (or main) into a pull request branch is a push, and a push cancels every
job still running on the old head. On 2026-10-21 base-merge pushes cut 167 Mac runner-minutes of
running jobs in 55 minutes (leo-workspace research/cmux-ci-repush-waste-2026-10-21.md). Base reds
never hold a merge, so a branch needs the base once, right before landing, or when GitHub says it
conflicts.

  base_merge_warning.py --pre-push [--repo DIR]   the pre-push hook: reads git's pushed-refs lines
  base_merge_warning.py --claude-hook             a Claude Code PreToolUse(Bash) hook: reads its JSON

--pre-push warns when the pushed commits include a clean merge of the base into the branch while
the old head still has checks queued or running. --claude-hook adds the same warning as context to
a `gh api .../pulls/N/update-branch` call. Either one says nothing when GitHub can't be read.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ZERO_SHA = "0" * 40
BASE_BRANCHES = ("feat-cmux-next", "main")
TIMEOUT = 15  # seconds for one gh or git call: a slow GitHub or a huge range never holds a push long
# `gh api repos/OWNER/REPO/pulls/N/update-branch` ({owner}/{repo} is gh's placeholder for this checkout's repo)
# and `gh pr update-branch N`.
UPDATE_BRANCH = re.compile(r"repos/([\w.-]+/[\w.-]+|\{owner\}/\{repo\})/pulls/(\d+)/update-branch")
PR_UPDATE_BRANCH = re.compile(r"\bgh\s+pr\s+update-branch\s+(?:.*?\s)?#?(\d+)\b")
REPO_FLAG = re.compile(r"(?:-R|--repo)[\s=]+([\w.-]+/[\w.-]+)")
ADVICE = ("Merge the base once, right before landing, or when GitHub says the PR conflicts; "
          "base reds never hold a merge.")


def git(repo: Path, *args: str) -> str:
    try:
        done = run_bounded(["git", "-C", str(repo), *args], capture_output=True, text=True, timeout=TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return ""
    return done.stdout.strip() if done.returncode == 0 else ""


def is_ancestor(repo: Path, commit: str, ref: str) -> bool:
    try:
        return run_bounded(["git", "-C", str(repo), "merge-base", "--is-ancestor", commit, ref],
                              capture_output=True, timeout=TIMEOUT).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def gh(*args: str) -> str | None:
    try:
        done = run_bounded(["gh", *args], capture_output=True, text=True, timeout=TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout.strip() if done.returncode == 0 else None


def running_checks(slug: str, sha: str) -> int | None:
    """Check runs on `sha` that have not finished, or None when GitHub can't be read."""
    out = gh("api", f"repos/{slug}/commits/{sha}/check-runs?per_page=100",
             "--jq", '[.check_runs[] | select(.status != "completed")] | length')
    return int(out) if out and out.isdigit() else None


def repo_slug(repo: Path) -> str | None:
    url = git(repo, "remote", "get-url", "origin")
    found = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?$", url)
    return found.group(1) if found else None


_ORIG_GIT = git


def _verify_commits_batch(repo: Path, shas: list[str]) -> set[str]:
    """Verify many commit SHAs in one `git cat-file --batch-check` fork."""
    unique = [s for s in dict.fromkeys(shas) if s and "\n" not in s and "\r" not in s]
    if not unique:
        return set()
    if git is not _ORIG_GIT or len(unique) == 1:
        return {s for s in unique if git(repo, "rev-parse", "-q", "--verify", f"{s}^{{commit}}")}
    try:
        done = run_bounded(
            ["git", "-C", str(repo), "cat-file", "--batch-check=%(objecttype)"],
            input="".join(f"{s}^{{commit}}\n" for s in unique),
            capture_output=True,
            text=True,
            timeout=TIMEOUT,
        )
    except (OSError, subprocess.SubprocessError):
        return set()
    if done.returncode != 0:
        return {s for s in unique if git(repo, "rev-parse", "-q", "--verify", f"{s}^{{commit}}")}
    return {sha for sha, line in zip(unique, done.stdout.splitlines()) if line.strip() == "commit"}


def _is_clean_base_merge(repo: Path, bases: list[str], merge: str, tree: str, parents: list[str]) -> str | None:
    if len(bases) > 1:
        with ThreadPoolExecutor(max_workers=len(bases)) as pool:
            if not any(pool.map(lambda ref: is_ancestor(repo, parents[1], ref), bases)):
                return None
    elif not is_ancestor(repo, parents[1], bases[0]):
        return None
    merged = git(repo, "merge-tree", "--write-tree", *parents).splitlines()
    return merge if merged and merged[0] == tree else None


def clean_base_merges(repo: Path, old: str, new: str, *, bases: list[str] | None = None) -> list[str]:
    """The branch's own merges in old..new (first parent, none already on a base branch) whose second parent
    is on a base branch and whose tree is exactly what merging the parents gives (no conflict resolution, no
    other change). A base merge brings in the base's own merge commits; those are not the branch's."""
    if bases is None:
        base_refs = [f"refs/remotes/origin/{name}" for name in BASE_BRANCHES]
        bases = [ref for ref in git(repo, "for-each-ref", "--format=%(refname)", *base_refs).splitlines() if ref]
    if not bases:
        return []
    candidates: list[tuple[str, str, list[str]]] = []
    for row in git(repo, "log", "--first-parent", "--merges", "--format=%H%x09%T%x09%P",
                   f"{old}..{new}", "--not", *bases).splitlines():
        fields = row.split("\t")
        if len(fields) != 3:
            continue
        merge, tree, parents_text = fields
        parents = parents_text.split()
        if len(parents) == 2:
            candidates.append((merge, tree, parents))
    if not candidates:
        return []
    if len(candidates) == 1:
        hit = _is_clean_base_merge(repo, bases, *candidates[0])
        return [hit] if hit else []
    workers = min(4, len(candidates))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [pool.submit(_is_clean_base_merge, repo, bases, m, t, ps) for m, t, ps in candidates]
        for fut in futs:
            hit = fut.result()
            if hit:
                return [hit]
    return []


def pre_push(repo: Path, lines: list[str]) -> list[str]:
    parsed: list[tuple[str, str, str]] = []
    for line in lines:
        parts = line.split()
        if len(parts) != 4 or ZERO_SHA in (parts[1], parts[3]):
            continue  # a deletion or a new branch: no old head whose CI could be cut
        local, remote_ref, remote = parts[1], parts[2], parts[3]
        branch = remote_ref.removeprefix("refs/heads/")
        if branch in BASE_BRANCHES:
            continue
        parsed.append((branch, remote, local))
    if not parsed:
        return []
    base_refs = [f"refs/remotes/origin/{name}" for name in BASE_BRANCHES]
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_known = pool.submit(_verify_commits_batch, repo, [r for _, r, _ in parsed])
        f_bases = pool.submit(git, repo, "for-each-ref", "--format=%(refname)", *base_refs)
        known_remotes = f_known.result()
        bases = [ref for ref in f_bases.result().splitlines() if ref]
    if not bases:
        return []
    eligible = [(branch, remote, local) for branch, remote, local in parsed if remote in known_remotes]
    if not eligible:
        return []
    if len(eligible) > 1:
        with ThreadPoolExecutor(max_workers=min(4, len(eligible))) as pool:
            futs = [pool.submit(clean_base_merges, repo, remote, local, bases=bases) for _, remote, local in eligible]
            matched = [(branch, remote) for (branch, remote, _), fut in zip(eligible, futs) if fut.result()]
    else:
        branch, remote, local = eligible[0]
        matched = [(branch, remote)] if clean_base_merges(repo, remote, local, bases=bases) else []
    if not matched:
        return []
    warnings = []
    slug = repo_slug(repo)
    # GitHub unread once is not asked again for this push's other refs (cmux#41715 review): each ask has a TIMEOUT
    # limit, and a down or signed-out gh cost it once per pushed branch with a base merge.
    unreadable = False
    for branch, remote in matched:
        if unreadable:
            break
        running = running_checks(slug, remote) if slug else None
        unreadable = running is None
        if running:
            warnings.append(f"base-merge warning: this push merges the base into {branch} while {running} check(s) "
                            f"still run on its old head {remote[:12]}; the push cancels them. {ADVICE}")
    return warnings


def claude_hook(payload: dict) -> str | None:
    command = (payload.get("tool_input") or {}).get("command") or ""
    found = UPDATE_BRANCH.search(command)
    if found:
        slug, number = found.groups()
    elif (found := PR_UPDATE_BRANCH.search(command)):
        number = found.group(1)
        repo_flag = REPO_FLAG.search(command)
        slug = repo_flag.group(1) if repo_flag else "{owner}/{repo}"
    else:
        return None
    if slug == "{owner}/{repo}":
        slug = repo_slug(Path(payload.get("cwd") or "."))
        if not slug:
            return None
    head = gh("api", f"repos/{slug}/pulls/{number}", "--jq", ".head.sha")
    running = running_checks(slug, head) if head else None
    if not running:
        return None
    return (f"base-merge warning: update-branch on #{number} cancels the {running} check(s) still running on "
            f"its head {head[:12]}. {ADVICE} If it needs the base now, wait until its checks finish.")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--pre-push", action="store_true")
    mode.add_argument("--claude-hook", action="store_true")
    parser.add_argument("--repo", default=".")
    args = parser.parse_args(argv)
    if args.pre_push:
        for warning in pre_push(Path(args.repo), sys.stdin.read().splitlines()):
            print(warning, file=sys.stderr)
        return 0
    try:
        payload = json.loads(sys.stdin.read() or "{}")
    except json.JSONDecodeError:
        return 0
    context = claude_hook(payload)
    if context:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": context}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
