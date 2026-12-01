#!/usr/bin/env python3
"""Why does NOW's base_red_rate say "base-red-watch recorded no push red whose range holds the culprit" for a row?

cmuxterm-hq's now_base_reds_per_100.py names a base red's check from base-red-watch's pages.jsonl: a page bullet
"`job` ... (first red at R, last green at G)" whose first-parent range (G, R] holds the culprit, that names the culprit
(or starts at it), and that was paged at most an hour after the fix landed. This sorts the rows it left with no check:

- `late_wide`: a page's range holds and names the culprit, but it was paged more than an hour after the fix. Those
  pages bound a long batch red once a green comes back, and their ranges are wide (2026-12-01: median 380 commits),
  so they name most landings in them as suspects.
- `held_not_named`: a range holds the culprit but neither names it nor starts at it.
- `no_range`: no page's range holds the culprit; `mentioned` when a page names it with no range.
- `not_in_history`: the culprit is not in the first-parent history read.

It also prints each class's narrowest holding range (commits) and, for `late_wide`, how many rows' fix message
names the late page's job (`--fix-words`): the test of whether taking late pages would name the right check.

    tools/now show now.json > now.json                                # any now.json with base_red_rate.rows
    lane-gh fetch manaflow-ai/cmuxterm-hq --dir D --branch reconciler-state/base-red-watch --depth 1 --path pages.jsonl
    git -C D show origin/reconciler-state/base-red-watch:pages.jsonl > pages.jsonl
    python3 scripts/measure/base_red_no_push_red.py --now now.json --pages pages.jsonl [--repo .] [--json]

Reads local git only (`git log --first-parent origin/feat-cmux-next`), no GitHub API.
"""

from __future__ import annotations

import argparse
import collections
import datetime as dt
import json
import re
import statistics
import subprocess
import sys

WHY = "base-red-watch recorded no push red whose range holds the culprit"
RANGE = re.compile(r"`([^`]+)`[^\n`]*?\(first red at ([0-9a-f]{7,40}), last green at ([0-9a-f]{7,40})\)")
LATE = dt.timedelta(hours=1)


def parse_ts(s: str | None) -> dt.datetime | None:
    if not s:
        return None
    try:
        return dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None


def ranges(pages_text: str) -> list[dict]:
    """Every ranged bullet of pages.jsonl, as now_base_reds_per_100.parse_pages reads them."""
    out = []
    for line in pages_text.splitlines():
        try:
            page = json.loads(line)
        except ValueError:
            continue
        if not isinstance(page, dict) or not isinstance(page.get("text"), str):
            continue
        for part in re.split(r"\n(?=- `)", page["text"]):
            m = RANGE.search(part)
            if m:
                out.append({"job": m[1], "red": m[2], "green": m[3], "ts": page.get("ts"), "text": part[m.end():],
                            "page": page["text"]})
    return out


def names(text: str, sha: str, pr: int | None) -> bool:
    return sha[:12] in text or bool(pr and re.search(rf"#{pr}\b", text))


def job_words(job: str) -> list[str]:
    """A job's distinctive words: its last ` / ` part and bundled check, 5+ characters, not a plain word."""
    head, *checks = job.split(" › ")
    words = [head.rsplit(" / ", 1)[-1], *checks]
    words += [re.sub(r"\.(test|spec)\.[jt]sx?$|\.[a-z]+$", "", c.rsplit("/", 1)[-1]) for c in checks]
    return [w for w in words if len(w) >= 5 and not w.isalpha()]


def fix_names_job(fix_text: str, job: str) -> bool:
    text = fix_text.lower()
    return any(re.search(rf"(?<![\w-]){re.escape(w.lower())}(?![\w-])", text) for w in job_words(job))


def classify(row: dict, position: dict[str, int], rngs: list[dict], pages_text: list[str]) -> tuple[str, dict | None]:
    """(class, the narrowest range holding the culprit or None)."""
    def pos(s: str | None) -> int | None:
        return position.get(s[:12]) if s else None

    at = pos(row.get("culprit"))
    if at is None:
        return "not_in_history", None
    fixed = parse_ts(row.get("date"))
    holding = [g for g in rngs if pos(g["red"]) is not None and pos(g["green"]) is not None
               and pos(g["red"]) <= at < pos(g["green"])]
    narrow = min(holding, key=lambda g: pos(g["green"]) - pos(g["red"])) if holding else None
    claimed = [g for g in holding if names(g["text"], row["culprit"], row.get("culprit_pr")) or pos(g["red"]) == at]
    if claimed:
        seen = [parse_ts(g["ts"]) for g in claimed]
        if fixed and all(s and s > fixed + LATE for s in seen):
            return "late_wide", min(claimed, key=lambda g: pos(g["green"]) - pos(g["red"]))
        return "claimed_in_time", narrow
    if holding:
        return "held_not_named", narrow
    if any(names(t, row["culprit"], row.get("culprit_pr")) for t in pages_text):
        return "no_range_mentioned", None
    return "no_range", None


def first_parent(repo: str, ref: str) -> tuple[dict[str, int], dict[str, str]]:
    """sha[:12] -> index (0 newest) and sha[:12] -> full message, first-parent."""
    log = subprocess.run(["git", "-C", repo, "log", "--first-parent", "--since=30 days ago", "--format=%H%x1f%B%x1e",
                          ref], check=True, capture_output=True, text=True, errors="replace").stdout
    position, message = {}, {}
    for i, rec in enumerate(r for r in log.split("\x1e") if r.strip()):
        sha, _, body = rec.strip("\n").partition("\x1f")
        position.setdefault(sha[:12], i)
        message[sha[:12]] = body
    return position, message


def measure(rows: list[dict], position: dict[str, int], message: dict[str, str], pages_text: str) -> dict:
    rngs = ranges(pages_text)
    raw = [json.loads(line).get("text", "") for line in pages_text.splitlines() if line.strip().startswith("{")]
    target = [r for r in rows if r.get("why") == WHY]
    counts, spans, examples = collections.Counter(), collections.defaultdict(list), collections.defaultdict(list)
    fix_agrees = 0
    for r in target:
        cls, g = classify(r, position, rngs, raw)
        counts[cls] += 1
        if g:
            spans[cls].append(position[g["green"][:12]] - position[g["red"][:12]])
        if cls == "late_wide" and g and fix_names_job(message.get(r["sha"][:12], r.get("subject", "")), g["job"]):
            fix_agrees += 1
        if len(examples[cls]) < 3:
            examples[cls].append({"fix": r.get("pr"), "culprit_pr": r.get("culprit_pr"), "job": g["job"] if g else None})
    return {"rows": len(target), "by_class": dict(counts.most_common()),
            "median_span": {k: statistics.median(v) for k, v in spans.items()},
            "late_wide_fix_names_job": fix_agrees, "examples": dict(examples)}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--now", required=True)
    ap.add_argument("--pages", required=True)
    ap.add_argument("--repo", default=".")
    ap.add_argument("--ref", default="origin/feat-cmux-next")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    with open(a.now) as f:
        rows = (json.load(f).get("base_red_rate") or {}).get("rows") or []
    with open(a.pages) as f:
        pages_text = f.read()
    position, message = first_parent(a.repo, a.ref)
    out = measure(rows, position, message, pages_text)
    if a.json:
        print(json.dumps(out, indent=1))
        return 0
    print(f"{out['rows']} rows say: {WHY}")
    for k, v in out["by_class"].items():
        span = out["median_span"].get(k)
        print(f"  {v:4d} {k}" + (f" (narrowest holding range, median {span:g} commits)" if span is not None else ""))
    late = out["by_class"].get("late_wide", 0)
    if late:
        print(f"  late_wide: the fix's message names the late page's job on {out['late_wide_fix_names_job']} of {late}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
