#!/usr/bin/env python3
# guard-inputs: scripts/ci/base_red_fix_dedup.py scripts/ci/base-red-fix-hook.sh
"""Refuse a second pull request for a base red that already has an open fix: join that one instead.

On 2026-12-06 feat-cmux-next stopped compiling after #75699, and within two hours agents opened five
fix pull requests for that one break (#75736, #75738, #75795, #75808, #75809), each from a session
that did not look for the others. Each one queued its own compile, review and land gates while every
other pull request waited on the base.

  base_red_fix_dedup.py --claude-hook   a Claude Code PreToolUse(Bash) hook on `gh pr create`
  base_red_fix_dedup.py --pr N          the open fixes of the break pull request N fixes (land queue)

A pull request is a base-red fix when its title or body says so (`base red`, `Base-red-sig:`,
`does not compile`, ...). Two fixes are for the same break when both name the same pull request
(`#75699`, the one that broke the base) or both change one file. The hook refuses the `gh pr create`
of a base-red fix while another open one is for the same break, and names it: review it, push to
it, or comment there. A new pull request goes ahead when its body gives the reason the open one
cannot be the fix, on a line `base-red-fix-duplicate-ok: REASON`. GitHub unread, or a command
it cannot read, refuses nothing.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import re
import shlex
import subprocess
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

BASE = "feat-cmux-next"
TIMEOUT = 15  # seconds for one gh or git call
FIX_WORDS = re.compile(
    r"base[- ]red|base[- ]break|base is red|base-red-sig:|does not compile|doesn't compile|"
    r"no longer compiles|compiles? again|fails to compile|invalid redeclaration",
    re.I,
)
PR_REF = re.compile(r"(?:#|/pull/)(\d{3,})\b")
OVERRIDE = re.compile(r"^\s*base-red-fix-duplicate-ok:\s*\S", re.I | re.M)
CREATE = re.compile(r"\bgh\s+pr\s+create\b")


def run(*args: str, cwd: str | None = None) -> str | None:
    try:
        done = run_bounded(list(args), capture_output=True, text=True, timeout=TIMEOUT, cwd=cwd)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout if done.returncode == 0 else None


def is_fix(text: str) -> bool:
    return bool(FIX_WORDS.search(text))


def refs(text: str, own: int | None = None) -> set[int]:
    return {int(n) for n in PR_REF.findall(text)} - ({own} if own else set())


def same_break(mine: dict, other: dict) -> bool:
    """Whether two base-red fixes are for one break: a shared named pull request, or a shared file."""
    if mine["refs"] & other["refs"]:
        return True
    return bool(set(mine["files"]) & set(other["files"]))


def open_fixes(slug: str) -> list[dict] | None:
    """The open pull requests into the base that say they fix a base red, or None when unread."""
    out = run("gh", "pr", "list", "-R", slug, "--base", BASE, "--state", "open", "--limit", "100",
              "--search", "sort:created-desc", "--json", "number,title,body,headRefName,files,url")
    if out is None:
        return None
    try:
        rows = json.loads(out)
    except json.JSONDecodeError:
        return None
    fixes = []
    for row in rows:
        text = f"{row.get('title') or ''}\n{row.get('body') or ''}"
        if not is_fix(text):
            continue
        fixes.append({
            "number": row["number"], "title": row.get("title") or "", "url": row.get("url") or "",
            "branch": row.get("headRefName") or "", "refs": refs(text, row["number"]),
            "files": [f["path"] for f in row.get("files") or []],
        })
    return fixes


def duplicates(mine: dict, fixes: list[dict]) -> list[dict]:
    return [f for f in fixes
            if f["number"] != mine.get("number") and f["branch"] != mine.get("branch") and same_break(mine, f)]


def parse_create(command: str, cwd: str, *, skip_git_if_non_fix: bool = False) -> dict | None:
    """Title, body, branch, repo and changed files of a `gh pr create` command, or None."""
    found = CREATE.search(command)
    if not found:
        return None
    try:
        words = shlex.split(command[found.start():])
    except ValueError:
        return None
    title = body = repo = head = ""
    base = BASE
    i = 0
    while i < len(words):
        word, value = words[i], words[i + 1] if i + 1 < len(words) else ""
        key, eq, inline = word.partition("=")
        if eq and key.startswith("--"):
            word, value, step = key, inline, 1
        else:
            step = 2
        if word in ("-t", "--title"):
            title = value
        elif word in ("-b", "--body"):
            body = value
        elif word in ("-F", "--body-file"):
            path = Path(value).expanduser()
            path = path if path.is_absolute() else Path(cwd) / path
            try:
                body = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                return None
        elif word in ("-R", "--repo"):
            repo = value
        elif word in ("-H", "--head"):
            head = value
        elif word in ("-B", "--base"):
            base = value
        else:
            step = 1
        i += step
        if word in ("&&", ";", "|", "||"):
            break
    if base != BASE:
        return None
    text = f"{title}\n{body}"
    if skip_git_if_non_fix and (not is_fix(text) or OVERRIDE.search(text)):
        return None
    branch_from_flag = head.split(":")[-1]
    tasks: dict[str, tuple[str, ...]] = {"diff": ("git", "diff", "--name-only", f"origin/{BASE}...HEAD")}
    if not repo:
        tasks["remote"] = ("git", "remote", "get-url", "origin")
    if not branch_from_flag:
        tasks["branch"] = ("git", "rev-parse", "--abbrev-ref", "HEAD")
    if len(tasks) > 1:
        with ThreadPoolExecutor(max_workers=len(tasks)) as pool:
            futures = {k: pool.submit(run, *cmd, cwd=cwd) for k, cmd in tasks.items()}
            results = {k: fut.result() for k, fut in futures.items()}
    else:
        results = {k: run(*cmd, cwd=cwd) for k, cmd in tasks.items()}
    if not repo:
        url = results.get("remote") or ""
        m = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?\s*$", url)
        repo = m.group(1) if m else ""
    branch = branch_from_flag or (results.get("branch") or "").strip()
    diff = results.get("diff") or ""
    return {"repo": repo, "branch": branch, "text": text, "refs": refs(text),
            "files": [line for line in diff.splitlines() if line]}


def refusal(dups: list[dict]) -> str:
    named = "; ".join(f"#{d['number']} {d['title']} ({d['url']})" for d in dups)
    return (f"base-red fix already open: {named}. One break gets one fix pull request: review it, push your "
            "commit to its branch, or comment there with what is wrong with it. If it cannot be the fix, say "
            "why on a line `base-red-fix-duplicate-ok: REASON` in this pull request's body.")


def claude_hook(payload: dict, fixes_of=open_fixes) -> dict | None:
    if payload.get("tool_name") not in (None, "Bash"):
        return None
    command = (payload.get("tool_input") or {}).get("command") or ""
    mine = parse_create(command, payload.get("cwd") or ".", skip_git_if_non_fix=True)
    if not mine or not mine["repo"] or not is_fix(mine["text"]) or OVERRIDE.search(mine["text"]):
        return None
    fixes = fixes_of(mine["repo"])
    dups = duplicates(mine, fixes or [])
    if not dups:
        return None
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                   "permissionDecisionReason": refusal(dups)}}


def for_pr(slug: str, number: int, fixes_of=open_fixes) -> list[dict] | None:
    fixes = fixes_of(slug)
    if fixes is None:
        return None
    mine = next((f for f in fixes if f["number"] == number), None)
    return duplicates(mine, fixes) if mine else []


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--claude-hook", action="store_true")
    mode.add_argument("--pr", type=int)
    parser.add_argument("-R", "--repo", default="manaflow-ai/cmux")
    args = parser.parse_args(argv)
    if args.pr:
        dups = for_pr(args.repo, args.pr)
        if dups is None:
            print("base_red_fix_dedup: GitHub unread", file=sys.stderr)
            return 0
        for d in dups:
            print(f"#{d['number']}\t{d['title']}\t{d['url']}")
        return 1 if dups else 0
    try:
        payload = json.loads(sys.stdin.read() or "{}")
    except json.JSONDecodeError:
        return 0
    answer = claude_hook(payload)
    if answer:
        print(json.dumps(answer))
    return 0


if __name__ == "__main__":
    sys.exit(main())
