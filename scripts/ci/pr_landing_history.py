#!/usr/bin/env python3
"""Where a merged pull request's minutes go, push to landed, over the last N merges of a base branch.

Leo, 2026-11-30: "There's probably more stuff we can keep cutting" and "You guys will probably need to measure the
last thousand PRs". This reads the last N (default 1000) squash merges on the base and, per PR, the head it merged
from, and splits that head's time into:

  push to first runner   the head's first job created (or its first check suite, if earlier) to the first job that
                         started on a runner;
  push to landable       to the moment every gating job that ran on the head had finished, the green ones at their
                         first green ("(advisory)" jobs and `risk tier`/`risk evidence` gate nothing, as land-judge
                         reads them, and are left out);
  landable to merged     the merge tooling's share;
  push to merged         the whole.

and walks the critical path back from the last gating job to finish: within its workflow run, the job that finished
last before it was queued is the one it waited on (`needs:`), so each hop is a queue and a run, and the gap before
the run's first job is the workflow's own start. Each slow PR gets one cause: the biggest of those segments.

Data, all cached under --cache so a rerun costs nothing but what is new:
  - the merges, their size and the areas they touched: `git log` of --git-dir (no network);
  - per PR, its head, branch and the head's parents: one GraphQL query per 50 PRs (the `gh` CLI, so an App
    installation token when `gh` routes through one), cached per PR forever (a merged PR does not change);
  - every job's queue and run seconds, conclusion, head sha and step times: the CI controller's timing feed
    ($CI_TIMING_FEED, the base URL of a `/v1/github/timing/records` endpoint; no GitHub quota), cached per UTC hour
    once the hour is over.

    pr_landing_history.py --git-dir PATH [--base feat-cmux-next] [--count 1000] [--cache DIR]
        [--json-out FILE] [--rows-out FILE.jsonl] [--markdown-out FILE]
"""
from __future__ import annotations

import argparse
import collections
import datetime as dt
import gzip
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

# Commit statuses that gate nothing: land-judge's ADVISORY_STATUS_PREFIXES and the report-only contexts of
# the land-time ledger (land_time.py), whose stages this split agrees with. A status posted within LAND_REPOST_S of the
# merge is the lander's own re-post at the land (cmux-next/fast-gates against the new base), not a gate.
ADVISORY_STATUS = ("next-autoland / ", "ci cost", "merge-train")
LAND_REPOST_S = 120
# A merger's dispatch of the fast gates when the head's cmux-next/fast-gates status is stale or missing at landing
# (cmux-next-fast-gates.yml run-name): it runs on feat-cmux-next's tip, merged with the PR's head.
DISPATCH = re.compile(r"^cmux-next fast gates pr=(\d+)$")
ADVISORY = re.compile(r"\badvisory\)\s*$|(?:^|/)\s*risk (?:tier|evidence)\s*$|^warn$", re.IGNORECASE)
GREEN = {"success", "neutral", "skipped"}
# Bump CACHE_VERSION when PR_FIELDS changes: cached PRs of another version are read again.
CACHE_VERSION = 3
LAND_LABELS = {"ready-to-land", "full-ci"}
PR_FIELDS = """number additions deletions headRefName headRefOid createdAt isCrossRepository mergedBy { login }
  commits(last: 1) { nodes { commit { oid parents(first: 2) { nodes { oid } }
    status { contexts { context state createdAt } }
    checkSuites(first: 1) { nodes { createdAt } } } } }
  timelineItems(last: 40, itemTypes: [LABELED_EVENT, READY_FOR_REVIEW_EVENT]) { nodes { __typename
    ... on LabeledEvent { createdAt label { name } } ... on ReadyForReviewEvent { createdAt } } }"""
AREAS = (  # first match wins; a PR is in every area one of its files reaches
    ("ios", re.compile(r"^(cmux-next-ios|Packages/iOS)/")),
    ("mac-swift", re.compile(r"^(Packages/macOS|App|Native|Sources)/")),
    ("rust", re.compile(r"^cmux-tui/|\.rs$|Cargo\.(toml|lock)$")),
    ("web-ui", re.compile(r"^webviews/")),
    ("web-cloud", re.compile(r"^(web|backend|workers|services|clients)/")),
    ("ci", re.compile(r"^(\.github|scripts|tests|ci)/")),
    ("docs", re.compile(r"\.(md|mdx|txt)$|^(docs|plans|skills|release-notes)/")),
)


def when(text: str | None) -> float | None:
    if not text or text.startswith("0001-"):
        return None
    return dt.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def pct(values: list[float], p: float) -> float | None:
    v = sorted(x for x in values if x is not None)
    if not v:
        return None
    k = (len(v) - 1) * p / 100
    lo = int(k)
    hi = min(lo + 1, len(v) - 1)
    return round(v[lo] + (v[hi] - v[lo]) * (k - lo), 1)


def dist(values: list[float]) -> dict:
    v = [x for x in values if x is not None]
    return {"n": len(v), "p50": pct(v, 50), "p90": pct(v, 90), "p99": pct(v, 99),
            "sum": round(sum(v), 1)}


# ---------------------------------------------------------------- merges (git, no network)

def merges(git_dir: str, base: str, count: int) -> list[dict]:
    """The newest COUNT squash merges `(#N)` GitHub committed on origin/BASE and the areas their files reach (names
    only: a blobless clone has every tree; the line counts come from GraphQL)."""
    out = subprocess.run(
        ["git", "-C", git_dir, "log", f"origin/{base}", "--no-merges", "--format=@@%H%x09%ct%x09%cn%x09%s",
         "--name-only", f"-n{count * 3}"], check=True, capture_output=True, text=True).stdout
    rows: list[dict] = []
    cur = None
    for line in out.splitlines():
        if line.startswith("@@"):
            sha, ct, committer, subject = line[2:].split("\t", 3)
            m = re.search(r"\(#(\d+)\)$", subject)
            cur = None
            if m and committer == "GitHub":
                cur = {"pr": int(m.group(1)), "merge_sha": sha, "merged": float(ct), "files": 0, "lines": 0,
                       "areas": set()}
                rows.append(cur)
                if len(rows) > count:
                    rows.pop()
                    break
        elif cur is not None and line.strip():
            path = line.strip()
            cur["files"] += 1
            for area, rx in AREAS:
                if rx.search(path):
                    cur["areas"].add(area)
                    break
            else:
                cur["areas"].add("other")
    for r in rows:
        r["areas"] = sorted(r["areas"])
    return rows[:count]


# ---------------------------------------------------------------- PR heads (GraphQL, cached per PR)

def gh_graphql(query: str) -> dict:
    for attempt in range(4):
        p = subprocess.run(["gh", "api", "graphql", "-f", f"query={query}"], capture_output=True, text=True)
        if p.returncode == 0:
            return json.loads(p.stdout)["data"]
        print(f"graphql: {p.stderr.strip()[:300]}", file=sys.stderr)
        time.sleep(5 * (attempt + 1))
    raise SystemExit("graphql: gave up after 4 tries")


def pr_heads(repo: str, numbers: list[int], cache: Path, batch: int = 50) -> dict[int, dict]:
    d = cache / f"prs-v{CACHE_VERSION}"
    d.mkdir(parents=True, exist_ok=True)
    have = {}
    for n in numbers:
        f = d / f"{n}.json"
        if f.exists():
            have[n] = json.loads(f.read_text())
    todo = [n for n in numbers if n not in have]
    owner, name = repo.split("/", 1)
    for i in range(0, len(todo), batch):
        chunk = todo[i:i + batch]
        q = "query { repository(owner: \"%s\", name: \"%s\") { %s } }" % (
            owner, name, " ".join(f"p{n}: pullRequest(number: {n}) {{ {PR_FIELDS} }}" for n in chunk))
        data = gh_graphql(q)["repository"]
        for n in chunk:
            pr = data.get(f"p{n}")
            if pr:
                (d / f"{n}.json").write_text(json.dumps(pr))
                have[n] = pr
        print(f"prs: {min(i + batch, len(todo))}/{len(todo)} read", file=sys.stderr)
    return have


# ---------------------------------------------------------------- jobs (the controller's timing feed, cached per hour)

def feed_hour(feed: str, repo: str, hour: int, cache: Path) -> list[dict]:
    """Every job record that finished in [hour, hour+3600). Cached once the hour is over (plus a 10 min margin)."""
    d = cache / "feed"
    d.mkdir(parents=True, exist_ok=True)
    f = d / f"{hour}.jsonl.gz"
    if f.exists():
        with gzip.open(f, "rt") as fh:
            return [json.loads(line) for line in fh]
    out: dict[tuple, dict] = {}
    cursor = hour
    while True:
        url = f"{feed}/v1/github/timing/records?repo={repo}&limit=5000&since={cursor}"
        with urllib.request.urlopen(urllib.request.Request(url, headers={"Accept-Encoding": "gzip"}),
                                    timeout=120) as resp:
            raw = resp.read()
            if resp.headers.get("Content-Encoding") == "gzip":
                raw = gzip.decompress(raw)
        page = json.loads(raw)
        last = None
        done = not page.get("more")
        for x in page["records"]:
            t = when(x["at"])
            if t >= hour + 3600:
                done = True
                break
            out[(x.get("id"), x.get("attempt"))] = x
            last = t
        if done or last is None:
            break
        if int(last) <= cursor:
            raise SystemExit(f"feed: more than 5000 jobs finished in second {cursor}")
        cursor = int(last)
    recs = list(out.values())
    if hour + 3600 + 600 < time.time():
        with gzip.open(f, "wt") as fh:
            for x in recs:
                fh.write(json.dumps(x) + "\n")
    return recs


def jobs_by_sha(feed: str, repo: str, since: float, until: float, shas: set[str], cache: Path) -> dict[str, list]:
    by: dict[str, list] = collections.defaultdict(list)
    hour = int(since) // 3600 * 3600
    seen = set()
    while hour < until:
        for x in feed_hour(feed, repo, hour, cache):
            s = x.get("sha")
            dispatch = DISPATCH.match(x.get("workflow") or "")
            if dispatch:  # a merger's fast gates dispatch runs on the base's tip: keyed by its PR, not a head
                s = f"pr={dispatch.group(1)}"
            elif s not in shas:
                continue
            # "Re-run failed jobs" copies each passed job into the new attempt with the same times: one execution
            key = (x.get("run"), x.get("job"), x.get("at"), x.get("seconds"))
            if key in seen:
                continue
            seen.add(key)
            by[s].append(x)
        hour += 3600
    return by


# ---------------------------------------------------------------- one PR

def gating(job: dict) -> bool:
    return not (ADVISORY.search(job.get("workflow") or "") or ADVISORY.search(job.get("job") or ""))


def dispatches(row: dict, records: list[dict]) -> None:
    """The merge-time fast gates dispatches of the PR between its push and its merge: how many runs, their wall
    minutes, and the first one's queue time (they show as the `cmux-next/fast-gates` status after every job)."""
    runs: dict = collections.defaultdict(list)
    for x in records:
        done = when(x.get("at"))
        runs[x.get("run")].append((done - (x.get("seconds") or 0) - (x.get("queue") or 0), done))
    spans = sorted((min(a for a, _ in v), max(b for _, b in v)) for v in runs.values())
    spans = [(a, b) for a, b in spans if row["push"] - 60 <= a <= row["merged"]]
    row["fast_dispatches"] = len(spans)
    row["fast_dispatch_min"] = round(sum(b - a for a, b in spans) / 60, 1)
    row["first_dispatch"] = spans[0][0] if spans else None


def analyse(m: dict, pr: dict | None, jobs: list[dict], dispatch_records: list[dict] | None = None) -> dict:
    row = {k: m[k] for k in ("pr", "merged", "files", "lines", "areas")}
    if pr:
        row["lines"] = (pr.get("additions") or 0) + (pr.get("deletions") or 0)
    row.update({"head": None, "base_merge": None, "push": None, "first_start": None, "landable": None,
                "jobs": len(jobs), "path": [], "reds": 0, "cause": None})
    if not pr:
        row["cause"] = "no PR record"
        return row
    commit = ((pr.get("commits") or {}).get("nodes") or [{}])[0].get("commit") or {}
    row["head"] = pr["headRefOid"]
    row["base_merge"] = len((commit.get("parents") or {}).get("nodes") or []) == 2
    merged = m["merged"]
    js = []
    for x in jobs:
        done = when(x.get("at"))
        start = done - (x.get("seconds") or 0)
        queued = start - (x.get("queue") or 0)
        if start > merged or x.get("seg") not in (None, "pr"):
            continue
        js.append(dict(x, _done=done, _start=start, _queued=queued))
    if not js:
        row["cause"] = "no jobs in the feed for the head"
        return row
    suites = ((commit.get("checkSuites") or {}).get("nodes") or [])
    suite0 = when(suites[0]["createdAt"]) if suites else None
    push = min([j["_queued"] for j in js] + ([suite0] if suite0 and suite0 > min(j["_queued"] for j in js) - 3600
                                              else []))
    row["push"] = push
    row["first_start"] = min(j["_start"] for j in js)
    # The land ask: the last `ready-to-land` or `full-ci` label before the merge (the land tier runs on it), else the
    # last ready for review, never before the push. Push to ask is the author's time, not CI's.
    events = (pr.get("timelineItems") or {}).get("nodes") or []
    asks = [when(e["createdAt"]) for e in events if e.get("__typename") == "LabeledEvent"
            and ((e.get("label") or {}).get("name") in LAND_LABELS) and when(e["createdAt"]) <= merged]
    ready = [when(e["createdAt"]) for e in events if e.get("__typename") == "ReadyForReviewEvent"
             and when(e["createdAt"]) <= merged]
    pick = max(asks) if asks else max(ready) if ready else push
    row["ask"] = max(push, pick)
    row["ask_kind"] = "push" if pick <= push else "label" if asks else "ready"
    row["merged_by"] = (pr.get("mergedBy") or {}).get("login")
    dispatches(row, dispatch_records or [])
    # landable: every gating job finished; a job key's first green counts (a later rerun does not move it)
    keys: dict[tuple, dict] = {}
    for j in sorted(js, key=lambda j: j["_done"]):
        if not gating(j):
            continue
        k = (j.get("workflow"), j.get("job"))
        green = (j.get("conclusion") or "") in GREEN
        if k not in keys:
            keys[k] = {"green": j if green else None, "last": j}
        else:
            if green and keys[k]["green"] is None:
                keys[k]["green"] = j
            keys[k]["last"] = j
        if not green and (j.get("conclusion") or "") not in ("cancelled",):
            row["reds"] += 1
    if not keys:
        row["cause"] = "no gating jobs"
        return row
    finish = {k: (v["green"] or v["last"]) for k, v in keys.items()}
    crit = max(finish.values(), key=lambda j: j["_done"])
    row["landable"] = crit["_done"]
    # Commit statuses (a fleet job's verdict, the land tier, UI proof) gate too: the last one to reach its final state
    # before the merge, if after every job, is what the head waited on last. Pending ones that never moved are left out.
    statuses = [(when(c["createdAt"]), c["context"]) for c in ((commit.get("status") or {}).get("contexts") or [])
                if c.get("state") in ("SUCCESS", "FAILURE", "ERROR") and not c["context"].startswith(ADVISORY_STATUS)
                and when(c["createdAt"]) and when(c["createdAt"]) <= merged - LAND_REPOST_S]
    last_status = max(statuses, default=None)
    row["jobs_green"] = row["landable"]
    row["last_status"] = None
    if last_status and last_status[0] > row["landable"]:
        row["landable"], row["last_status"] = last_status
    row["crit_had_red"] = any(
        (j.get("conclusion") or "") not in GREEN | {"cancelled"} for j in js
        if (j.get("workflow"), j.get("job")) == (crit.get("workflow"), crit.get("job")) and j["_done"] < crit["_done"])
    # the critical chain: within the run, the job that finished last before this one was queued
    run_jobs = [j for j in js if j.get("run") == crit.get("run")]
    chain = [crit]
    while True:
        cur = chain[-1]
        before = [j for j in run_jobs if j["_done"] <= cur["_queued"] + 5 and j is not cur and j not in chain]
        if not before:
            break
        chain.append(max(before, key=lambda j: j["_done"]))
    chain.reverse()
    row["run_first"] = min(j["_queued"] for j in run_jobs)
    row["path"] = [{"workflow": j.get("workflow"), "job": j.get("job"), "runner": j.get("runner"),
                    "queued_at": j["_queued"], "start_at": j["_start"], "done_at": j["_done"],
                    "queue": round((j.get("queue") or 0) / 60, 1), "ran": round((j.get("seconds") or 0) / 60, 1),
                    "steps": j.get("steps") or []} for j in chain]
    return row


def segments(row: dict) -> dict[str, float]:
    """Push to merged as labelled minutes that add up to it: the author's share (push to the land ask), then CI's
    critical path after the ask (the critical run's start, each needs hop's queue and run), then the merge's."""
    if row.get("landable") is None or row.get("push") is None:
        return {}
    ask, landable = row["ask"], row["landable"]
    seg: dict[str, float] = collections.defaultdict(float)
    seg["author: push to land ask (not CI)"] = (ask - row["push"]) / 60

    def clip(a: float, b: float) -> float:  # minutes of [a, b] inside [ask, landable]
        return max(0.0, min(b, landable) - max(a, ask)) / 60

    accounted = clip(ask, row["run_first"])
    seg["workflow start: land ask (or push) to the critical run's first job"] += accounted
    for hop in row["path"]:
        name = f"{hop['workflow']} / {hop['job']}"
        q, r = clip(hop["queued_at"], hop["start_at"]), clip(hop["start_at"], hop["done_at"])
        seg[f"queue: {name}"] += q
        seg[f"run: {name}"] += r
        accounted += q + r
    jobs_green = max(min(row.get("jobs_green") or landable, landable), ask)
    gap = max(jobs_green - ask, 0) / 60 - accounted
    if gap > 0.2:
        seg["gaps between needs hops (other runs, reruns)"] += gap
    if landable > jobs_green:
        seg[f"status after every job: {row['last_status']}"] += (landable - jobs_green) / 60
    seg["landable to merged (merge tooling)"] += max(row["merged"] - max(landable, ask), 0) / 60
    return {k: round(v, 1) for k, v in seg.items() if v > 0.05}


# ---------------------------------------------------------------- report

def size_bucket(lines: int) -> str:
    return "S (<50 lines)" if lines < 50 else "M (50-499)" if lines < 500 else "L (500+)"


def report(rows: list[dict]) -> dict:
    ok = [r for r in rows if r.get("landable") is not None]
    mins = lambda r, a, b: None if r.get(a) is None or r.get(b) is None else (r[b] - r[a]) / 60  # noqa: E731
    metrics = {
        "push_to_first_runner": lambda r: mins(r, "push", "first_start"),
        "push_to_land_ask": lambda r: mins(r, "push", "ask"),
        "ask_to_landable": lambda r: max(mins(r, "ask", "landable"), 0),
        "landable_to_merged": lambda r: (r["merged"] - max(r["landable"], r["ask"])) / 60,
        "ask_to_merged": lambda r: mins(r, "ask", "merged"),
        "push_to_merged": lambda r: mins(r, "push", "merged"),
    }
    out: dict = {"prs": len(rows), "measured": len(ok),
                 "unmeasured": collections.Counter(r["cause"] for r in rows if r.get("landable") is None),
                 "overall": {k: dist([f(r) for r in ok]) for k, f in metrics.items()}}
    splits = {
        "size": lambda r: [size_bucket(r["lines"])],
        "area": lambda r: r["areas"],
        "hour_utc": lambda r: [f"{dt.datetime.fromtimestamp(r['push'], dt.timezone.utc).hour:02d}"],
        "base_merge_head": lambda r: ["base-merge head" if r["base_merge"] else "own commit head"],
        "critical_had_red": lambda r: ["rerun after red" if r.get("crit_had_red") else "first try"],
        "land_ask": lambda r: [f"asked by {r['ask_kind']}"],
        "merged_by": lambda r: [r.get("merged_by") or "?"],
    }
    for name, key in splits.items():
        groups: dict[str, list] = collections.defaultdict(list)
        for r in ok:
            for g in key(r):
                groups[g].append(r)
        out[f"by_{name}"] = {g: {k: dist([f(r) for r in rs]) for k, f in metrics.items()}
                            for g, rs in sorted(groups.items())}
    with_d = [r for r in ok if r.get("fast_dispatches")]
    out["fast_dispatches"] = {
        "prs_with_one": len(with_d), "share_pct": round(100 * len(with_d) / max(len(ok), 1), 1),
        "runs": sum(r["fast_dispatches"] for r in ok),
        "per_pr": dict(sorted(collections.Counter(r.get("fast_dispatches", 0) for r in ok).items())),
        "first_dispatch_to_merged": dist([(r["merged"] - r["first_dispatch"]) / 60 for r in with_d]),
        "wall_min": dist([r["fast_dispatch_min"] for r in with_d])}
    # where the minutes are: the critical-path segments summed over every PR
    total: dict[str, list] = collections.defaultdict(list)
    for r in ok:
        for k, v in segments(r).items():
            total[k].append(v)
    out["segments"] = sorted(({"segment": k, "prs": len(v), "sum_min": round(sum(v), 1), "p50": pct(v, 50),
                               "p90": pct(v, 90)} for k, v in total.items()), key=lambda s: -s["sum_min"])
    # the critical job: which job decided landable, its queue and run
    crit: dict[str, list] = collections.defaultdict(list)
    for r in ok:
        if r["path"]:
            h = r["path"][-1]
            crit[f"{h['workflow']} / {h['job']}"].append(h)
    out["critical_jobs"] = sorted(({"job": k, "prs": len(v), "queue": dist([h["queue"] for h in v]),
                                    "ran": dist([h["ran"] for h in v])} for k, v in crit.items()),
                                  key=lambda c: -c["prs"])
    # steps inside the critical path's jobs
    steps: dict[str, list] = collections.defaultdict(list)
    for r in ok:
        for h in r["path"]:
            for s in h["steps"]:
                steps[f"{h['job']} :: {s.get('n')}"].append((s.get("s") or 0) / 60)
    out["critical_steps"] = sorted(({"step": k, "n": len(v), "sum_min": round(sum(v), 1), "p50": pct(v, 50),
                                     "p90": pct(v, 90)} for k, v in steps.items()), key=lambda s: -s["sum_min"])[:40]
    # the slowest by the time CI and the merge own (land ask to merged), each with its one biggest segment
    slow = sorted(ok, key=lambda r: -(r["merged"] - r["ask"]))[:20]
    out["slowest"] = []
    for r in slow:
        seg = {k: v for k, v in segments(r).items() if not k.startswith("author:")}
        cause = max(seg.items(), key=lambda kv: kv[1]) if seg else ("?", 0)
        out["slowest"].append({"pr": r["pr"], "ask_to_merged": round((r["merged"] - r["ask"]) / 60, 1),
                               "push_to_merged": round((r["merged"] - r["push"]) / 60, 1),
                               "cause": cause[0], "cause_min": cause[1]})
    return out


METRICS = ("push_to_first_runner", "push_to_land_ask", "ask_to_landable", "landable_to_merged", "ask_to_merged",
           "push_to_merged")


def markdown(rep: dict) -> str:
    L = [f"# PR landing history: {rep['measured']} of the last {rep['prs']} merges measured", ""]
    if rep["unmeasured"]:
        L.append("Not measured: " + ", ".join(f"{k}: {v}" for k, v in rep["unmeasured"].items()))
        L.append("")

    def drow(label, d):
        return f"| {label} | " + " | ".join(
            f"{d[m]['p50']} / {d[m]['p90']} / {d[m]['p99']} (n={d[m]['n']})" for m in
            METRICS) + " |"
    head = ("| | " + " | ".join(m.replace("_", " ") for m in METRICS) + " |\n|" + "---|" * (len(METRICS) + 1))
    L += ["## Minutes, p50 / p90 / p99", "", head, drow("all", rep["overall"]), ""]
    for split in ("by_size", "by_area", "by_land_ask", "by_merged_by", "by_base_merge_head", "by_critical_had_red",
                  "by_hour_utc"):
        L += [f"### {split.replace('_', ' ')}", "", head]
        L += [drow(g, d) for g, d in rep[split].items()]
        L.append("")
    fd = rep["fast_dispatches"]
    L += ["## Merge-time fast gates dispatches", "",
          f"{fd['prs_with_one']} PRs ({fd['share_pct']}%) had {fd['runs']} dispatches between push and merge; runs per "
          f"PR {fd['per_pr']}; first dispatch to merged p50/p90/p99 {fd['first_dispatch_to_merged']['p50']} / "
          f"{fd['first_dispatch_to_merged']['p90']} / {fd['first_dispatch_to_merged']['p99']} min (sum "
          f"{fd['first_dispatch_to_merged']['sum']}); their wall minutes per PR p50/p90 {fd['wall_min']['p50']} / "
          f"{fd['wall_min']['p90']}.", ""]
    L += ["## Where the minutes are (push to merged on the critical path, summed over PRs)", "", "| segment | PRs | sum min | p50 | p90 |",
          "|---|---|---|---|---|"]
    L += [f"| {s['segment']} | {s['prs']} | {s['sum_min']} | {s['p50']} | {s['p90']} |" for s in rep["segments"][:30]]
    L += ["", "## The job that decided landable", "", "| job | PRs | queue p50/p90 | ran p50/p90 |", "|---|---|---|---|"]
    L += [f"| {c['job']} | {c['prs']} | {c['queue']['p50']} / {c['queue']['p90']} | {c['ran']['p50']} / "
          f"{c['ran']['p90']} |" for c in rep["critical_jobs"][:20]]
    L += ["", "## Steps inside critical-path jobs", "", "| job :: step | n | sum min | p50 | p90 |", "|---|---|---|---|---|"]
    L += [f"| {s['step']} | {s['n']} | {s['sum_min']} | {s['p50']} | {s['p90']} |" for s in rep["critical_steps"][:25]]
    L += ["", "## The 20 slowest, land ask to merged, and the one segment that cost most", "",
          "| PR | ask to merged | push to merged | cause | its min |", "|---|---|---|---|---|"]
    L += [f"| #{s['pr']} | {s['ask_to_merged']} | {s['push_to_merged']} | {s['cause']} | {s['cause_min']} |"
          for s in rep["slowest"]]
    return "\n".join(L) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--git-dir", required=True)
    ap.add_argument("--repo", default="manaflow-ai/cmux")
    ap.add_argument("--base", default="feat-cmux-next")
    ap.add_argument("--count", type=int, default=1000)
    ap.add_argument("--cache", default=os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"),
                                                    "pr-landing-history"))
    ap.add_argument("--feed", default=os.environ.get("CI_TIMING_FEED"))
    ap.add_argument("--lookback-h", type=float, default=72, help="how far before the oldest merge to read jobs")
    ap.add_argument("--json-out")
    ap.add_argument("--rows-out")
    ap.add_argument("--markdown-out")
    args = ap.parse_args(argv)
    if not args.feed:
        raise SystemExit("set CI_TIMING_FEED (or --feed) to the CI controller's base URL")
    cache = Path(args.cache)
    ms = merges(args.git_dir, args.base, args.count)
    heads = pr_heads(args.repo, [m["pr"] for m in ms], cache)
    shas = {p["headRefOid"] for p in heads.values()}
    since = min(m["merged"] for m in ms) - args.lookback_h * 3600
    by = jobs_by_sha(args.feed, args.repo, since, max(m["merged"] for m in ms) + 60, shas, cache)
    rows = [analyse(m, heads.get(m["pr"]), by.get((heads.get(m["pr"]) or {}).get("headRefOid"), []),
                    by.get(f"pr={m['pr']}", [])) for m in ms]
    rep = report(rows)
    if args.rows_out:
        with open(args.rows_out, "w") as fh:
            for r in rows:
                fh.write(json.dumps(r) + "\n")
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(rep, indent=1, default=list))
    md = markdown(rep)
    if args.markdown_out:
        Path(args.markdown_out).write_text(md)
    else:
        print(md)
    return 0


if __name__ == "__main__":
    sys.exit(main())
