#!/usr/bin/env python3
"""Can git blame name a base red's culprit where NOW's base_red_rate leaves the check and culprit empty?

NOW's base_red_rate (cmuxterm-hq tools/fleet-reconcilers/now_base_reds_per_100.py) leaves a row's `checks` empty when
the fix names no culprit (cause `unknown`) or base-red-watch paged no push red whose range holds the culprit (cause
`pr`, "recorded no push red"); 314 of 453 rows on 2026-12-01. Without a check no PR-time gate can be priced for them.

This reads only local git. For each fix it blames the lines the fix changed at the fix's parent and takes the newest
commit, landed at most RECENT_DAYS before the fix, that wrote them (`blame`); failing that, the newest commit in that
time touching a file the fix touched (`touched`). It runs that rule on rows whose culprit NOW already names and counts
how often the two agree: the agreement is how far a blame fallback could be trusted for the empty rows.

    tools/now show now.json > now.json
    python3 scripts/measure/base_red_blame_culprit.py --now now.json [--since 2026-11-30] [--sample 30] [--json]

2026-12-01, feat-cmux-next: blame agreed with the named culprit on 5 of 30 rows (17%), so it is no fallback; the
30 empty rows since 11-30 split 19 `unknown` / 11 `pr`, and 3 of them are measurement PRs that fixed no red.
"""
from __future__ import annotations

import argparse
import collections
import json
import random
import re
import subprocess
import sys
from pathlib import Path

RECENT_DAYS = 14
MAX_HUNKS = 8  # blamed hunks per fix: a sweep fix touches hundreds; the first few hold the red's lines
_HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+")
_SHA = re.compile(r"^([0-9a-f]{40}) ")


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True).stdout


def hunks(diff: str) -> tuple[list[tuple[str, int, int]], list[str]]:
    """(path, start, count) of every old-side hunk that removed or changed lines, and every path the diff touches."""
    out, files, cur = [], [], None
    for line in diff.splitlines():
        if line.startswith("--- "):
            cur = line[6:] if line.startswith("--- a/") else None
        elif line.startswith("+++ "):
            path = cur or (line[6:] if line.startswith("+++ b/") else None)
            if path:
                files.append(path)
        elif cur and (m := _HUNK.match(line)):
            n = int(m[2] or 1)
            if n:
                out.append((cur, int(m[1]), n))
    return out, files


def blame_culprit(repo: Path, sha: str) -> tuple[str | None, str]:
    full = git(repo, "rev-parse", "--verify", "-q", f"{sha}^{{commit}}").strip()
    if not full:
        return None, "no_commit"
    at = int(git(repo, "log", "-1", "--format=%ct", full).strip())
    changed, files = hunks(git(repo, "diff", "-U0", "--no-renames", f"{full}^", full))
    when: dict[str, int] = {}
    for path, start, n in changed[:MAX_HUNKS]:
        for line in git(repo, "blame", "--porcelain", "-L", f"{start},+{n}", f"{full}^", "--", path).splitlines():
            if (m := _SHA.match(line)) and m[1] not in when:
                when[m[1]] = int(git(repo, "log", "-1", "--format=%ct", m[1]).strip() or 0)
    recent = [c for c, t in when.items() if 0 <= at - t < RECENT_DAYS * 86400]
    if recent:
        return max(recent, key=when.get)[:12], "blame"
    if files:
        c = git(repo, "log", "-1", "--format=%H", f"--since={RECENT_DAYS}.days.ago", f"{full}^", "--", *files[:30])
        if c.strip():
            return c.strip()[:12], "touched"
    return None, "none"


def report(rows: list[dict], since: str, sample: int, blame) -> dict:
    empty = [r for r in rows if not r.get("checks") and r["date"] >= since]
    named = [r for r in rows if r.get("culprit") and r.get("cause") == "pr"]
    random.Random(2).shuffle(named)
    agree = 0
    for r in named[:sample]:
        got, _ = blame(r["sha"])
        agree += bool(got) and got[:12] == r["culprit"][:12]
    hows = collections.Counter(blame(r["sha"])[1] for r in empty)
    return {"since": since, "empty_rows": len(empty), "by_cause": dict(collections.Counter(r["cause"] for r in empty)),
            "by_why": dict(collections.Counter(r["why"] for r in empty)), "empty_blame_how": dict(hows),
            "agreement": {"agree": agree, "of": min(sample, len(named))}}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--now", required=True, help="a NOW json with base_red_rate.rows")
    ap.add_argument("--repo", default=".", help="a feat-cmux-next checkout with full history")
    ap.add_argument("--since", default="", help="empty rows dated on or after this (ISO date)")
    ap.add_argument("--sample", type=int, default=30, help="named-culprit rows to score blame on")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    rows = (json.loads(Path(a.now).read_text()).get("base_red_rate") or {}).get("rows") or []
    out = report(rows, a.since, a.sample, lambda sha: blame_culprit(Path(a.repo), sha))
    if a.json:
        print(json.dumps(out, indent=2))
    else:
        g = out["agreement"]
        print(f"{out['empty_rows']} rows since {out['since'] or 'the window start'} with no check: {out['by_cause']}")
        for why, n in sorted(out["by_why"].items(), key=lambda kv: -kv[1]):
            print(f"  {n:4} {why}")
        print(f"blame names a culprit for them by: {out['empty_blame_how']}")
        print(f"blame agrees with NOW's named culprit on {g['agree']} of {g['of']} rows")
    return 0


if __name__ == "__main__":
    sys.exit(main())
