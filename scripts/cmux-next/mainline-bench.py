#!/usr/bin/env python3
"""Mainline bench: the fast benches after every merge to feat-cmux-next, change points over each metric's series,
an automatic bisect of a confirmed regression, and a trend record that shows wins as well as regressions.

Leo, 2026-12-15: "making sure we're always speedy/getting speedier!" This is the textbook practice (Chromium's perf
bots, perf.rust-lang.org) on our main line: one measurement per tip on one pinned host class, change-point detection
against each metric's own noise band (scripts/cmux-next/perf_changepoint.py), and a bisect across the merges a
measurement skipped. The workflow is .github/workflows/cmux-next-mainline-bench.yml.

What it measures, at one commit:
  - every product area's Linux `run` benches (docs/benches/relevance-map.toml, what `cmux-bench baselines record`
    runs once a day), REPEATS times each, wall seconds or the `bench_seconds=` the bench prints;
  - every Linux suite of scripts/cmux-next/mainline-bench.json (schema mainline-bench/v1), when the commit has it:
    a suite's cmd writes JSONL rows {metric, value (a median), p50, p95, n, unit, better}.

Where it keeps them: the cmux-ci-cache-next R2 bucket the bench baselines already use (public read, so NOW and a pull
request read with no secret; only the workflow's store job holds the key), one object per machine class and UTC day:

    <base>/bench-history/v1/<machine class>/days/<YYYY-MM-DD>.jsonl   rows (cmux-bench/v1 subset, one per metric)
    <base>/bench-history/v1/<machine class>/trend.json                  perf-trend/v1, every metric's series
    <base>/bench-history/v1/<machine class>/culprits.json               the culprits bisects named, newest last

A merge lands about every 48 s and one measurement takes minutes, so the workflow measures the tip (GitHub keeps one
pending run per concurrency group: the merges in between coalesce), and a confirmed change is bisected across them.

    mainline-bench.py measure --out ROWS [--sha SHA] [--repeats 5] [--areas A,B] [--suites FILE] [--only KEY]
    mainline-bench.py store --rows ROWS --into DIR [--from URL|DIR]
    mainline-bench.py detect --from URL|DIR --order FILE --out DIR [--days 14] [--class C]
    mainline-bench.py bisect --alarm FILE --repo DIR --out FILE [--runs 3] [--max-runs 7]
    mainline-bench.py backfill-plan --order FILE --days 7 [--every 6] [--have URL|DIR]
    mainline-bench.py mark-bisecting --alarms FILE --class C --out FILE      culprits.json with these alarms held
    mainline-bench.py publish --results DIR --class C --out FILE             culprits.json with the bisects' results

--order is `git rev-list --first-parent --reverse` of feat-cmux-next over the window (oldest first): a series is
ordered by commit, not by when it was measured (a backfill measures old commits late). Tests:
scripts/cmux-next/tests/test_mainline_bench.py (no network, no app; a virtual clock).
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import importlib.util
import json
import math
import os
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "scripts" / "bench"))
import perf_changepoint as cp  # noqa: E402

SCHEMA = "mainline-bench/v1"
TREND_SCHEMA = "perf-trend/v1"
PREFIX = "bench-history/v1"
DEFAULT_BASE = "https://ci-cache-next.cmux.com"
REGISTRY = HERE / "mainline-bench.json"
# Each area bench runs this many times per commit; its point is their median, n is the count. Five, not the
# baselines' three: a median of three moves with one slow run, and the series judges every point.
REPEATS = 5
HISTORY_DAYS = 14
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
PR_RE = re.compile(r"\(#(\d+)\)\s*$")


def base() -> str:
    return os.environ.get("CMUX_BENCH_HISTORY", DEFAULT_BASE).rstrip("/")


def machine_class() -> str:
    from benchlib import baselines
    return baselines.machine_class()


def utc(t: float | None = None) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() if t is None else t))


def key_of(row: dict) -> str:
    """A metric's identity: bench / metric. The machine class is the store's folder, not part of the key."""
    return f"{row['bench']}/{row['metric']}"


# ---------- measure ----------

def area_benches(areas: set[str] | None = None) -> list[dict]:
    """The Linux `run` benches of the relevance map: [{cmd, areas, budget_s}], each command once."""
    from benchlib import relevance
    rules = relevance.load_rules(relevance.MAP)
    picked = [{"name": r.name, "run": list(r.run), "budget_s": r.budget_s} for r in rules
              if r.kind == "area" and r.run and (not areas or r.name in areas)]
    return relevance.runs_for({"areas": picked})


def area_rows(results: list[dict], sha: str, mclass: str, at: str) -> list[dict]:
    """Rows of area bench results (pure): one per command that measured every repeat. bench is the command's first
    area's slug (`area:<slug>`), metric its bench id (baselines.bench_id), so a renamed area keeps its series only when
    its command did not change, and an edited command starts a new series, as the baselines do."""
    from benchlib import baselines
    out = []
    for r in results:
        reps = [x for x in r.get("repeats_s") or [] if isinstance(x, (int, float)) and math.isfinite(x)]
        if not reps or r.get("status") not in ("ok", "over-budget"):
            continue
        s = sorted(reps)
        out.append({"bench": "area:" + baselines.slug(r["areas"][0]), "metric": baselines.bench_id(r["cmd"]),
                    "value": statistics.median(s), "p50": statistics.median(s),
                    "p95": s[min(len(s) - 1, math.ceil(0.95 * len(s)) - 1)], "n": len(s), "unit": "s",
                    "better": "lower", "cmd": r["cmd"], "areas": r["areas"], "sha": sha, "class": mclass, "at": at})
    return out


def load_registry(path: Path = REGISTRY) -> list[dict]:
    try:
        doc = json.loads(path.read_text())
    except (OSError, ValueError):
        return []
    return [s for s in doc.get("suites") or [] if isinstance(s, dict) and s.get("name") and s.get("cmd")
            and s.get("where", "linux") == "linux"]


def suite_rows(suite: dict, lines: list[str], sha: str, mclass: str, at: str) -> list[dict]:
    """Rows from a suite's JSONL output (pure): a line without a finite value is skipped."""
    out = []
    for line in lines:
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if not isinstance(r, dict) or not r.get("metric"):
            continue
        v = cp.finite(r.get("value", r.get("p50")))
        if v is None:
            continue
        out.append({"bench": "suite:" + suite["name"], "metric": str(r["metric"]), "value": v,
                    "p50": cp.finite(r.get("p50")) if cp.finite(r.get("p50")) is not None else v,
                    "p95": cp.finite(r.get("p95")), "n": r.get("n"), "unit": r.get("unit") or "",
                    "better": r.get("better") if r.get("better") in ("lower", "higher") else "lower",
                    "suite": suite["name"], "sha": sha, "class": mclass, "at": at})
    return out


def run_suite(suite: dict, root: Path, timeout: float | None = None) -> tuple[list[str], str]:
    """Run one suite at root: (its JSONL lines, why it gave none)."""
    if suite.get("needs") and not (root / suite["needs"]).exists():
        return [], f"the commit has no {suite['needs']}"
    out = root / suite["out"] if suite.get("out") else None
    if out and out.exists():
        out.unlink()
    try:
        p = subprocess.run(["bash", "-c", suite["cmd"]], cwd=root, capture_output=True, text=True,
                           timeout=timeout or float(suite.get("timeout_s") or 600))
    except subprocess.TimeoutExpired:
        return [], "timed out"
    if p.returncode != 0:
        return [], f"exit {p.returncode}: {(p.stderr or p.stdout).strip()[-300:]}"
    text = out.read_text() if out and out.exists() else p.stdout
    return [ln for ln in text.splitlines() if ln.strip()], ""


def cmd_measure(a) -> int:
    from benchlib import relevance
    root = Path(a.root).resolve()
    sha = a.sha or subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True).stdout.strip()
    mclass, at = machine_class(), utc()
    rows: list[dict] = []
    only = a.only or ""
    if not a.no_areas:
        want = {x.strip() for x in a.areas.split(",") if x.strip()} or None
        runs = [r for r in area_benches(want) if not only or only == r["cmd"]]
        results = [relevance.run_one(r, a.timeout, root, a.repeats) for r in runs]
        rows += area_rows(results, sha, mclass, at)
        for r in results:
            if r.get("status") not in ("ok", "over-budget"):
                print(f"mainline-bench: {r['cmd']}: {r.get('status')} {r.get('detail', '')}", file=sys.stderr)
    for suite in load_registry(Path(a.suites) if a.suites else root / "scripts/cmux-next/mainline-bench.json"):
        if only and only != "suite:" + suite["name"]:
            continue
        lines, why = run_suite(suite, root)
        if why:
            print(f"mainline-bench: suite {suite['name']}: {why}", file=sys.stderr)
        rows += suite_rows(suite, lines, sha, mclass, at)
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    with open(a.out, "w") as f:
        for r in rows:
            f.write(json.dumps(r, sort_keys=True) + "\n")
    print(f"mainline-bench: {len(rows)} rows at {sha[:12]} on {mclass}")
    return 0 if rows else 1


# ---------- history ----------

def day_path(mclass: str, day: str) -> str:
    return f"{PREFIX}/{mclass}/days/{day}.jsonl"


def read_text(where: str, rel: str, timeout: float = 20) -> str | None:
    """An object of the store as text, or None when it is not there."""
    if where.startswith(("http://", "https://")):
        try:
            with urllib.request.urlopen(f"{where}/{rel}?t={int(time.time())}", timeout=timeout) as r:
                return r.read().decode()
        except urllib.error.HTTPError as e:
            if e.code in (403, 404):
                return None
            raise
    p = Path(where) / rel
    return p.read_text() if p.exists() else None


def parse_rows(text: str | None) -> list[dict]:
    out = []
    for line in (text or "").splitlines():
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if isinstance(r, dict) and r.get("bench") and r.get("metric") and cp.finite(r.get("value")) is not None:
            out.append(r)
    return out


def history(where: str, mclass: str, days: int, today: dt.date) -> list[dict]:
    rows = []
    for i in range(days, -1, -1):
        rows += parse_rows(read_text(where, day_path(mclass, (today - dt.timedelta(days=i)).isoformat())))
    return rows


def cmd_store(a) -> int:
    """Append ROWS to their UTC day's object, laid out under --into for the upload step (the day's object is read
    first from --from, so a day holds every run of it; the workflow's concurrency group keeps one writer)."""
    rows = parse_rows(Path(a.rows).read_text())
    if not rows:
        print("mainline-bench: store: no rows", file=sys.stderr)
        return 1
    by_day: dict[tuple[str, str], list[dict]] = {}
    for r in rows:
        by_day.setdefault((r["class"], r["at"][:10]), []).append(r)
    for (mclass, day), new in sorted(by_day.items()):
        rel = day_path(mclass, day)
        old = parse_rows(read_text(a.source or base(), rel))
        seen = {(r.get("sha"), key_of(r), r.get("at")) for r in old}
        merged = old + [r for r in new if (r.get("sha"), key_of(r), r.get("at")) not in seen]
        p = Path(a.into) / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in merged))
        print(f"mainline-bench: {rel}: {len(old)} + {len(merged) - len(old)} rows")
    return 0


# ---------- detect ----------

def series(rows: list[dict], order: list[str]) -> dict[str, list[dict]]:
    """Each metric's points in commit order (pure): one point per commit, the median of its measurements (a re-measure
    or a bisect run adds values, never a second point); commits outside order are dropped."""
    pos = {sha: i for i, sha in enumerate(order)}
    grouped: dict[str, dict[str, list[dict]]] = {}
    for r in rows:
        if r.get("sha") in pos:
            grouped.setdefault(key_of(r), {}).setdefault(r["sha"], []).append(r)
    out = {}
    for key, by_sha in grouped.items():
        pts = []
        for sha in sorted(by_sha, key=pos.__getitem__):
            rs = by_sha[sha]
            pts.append({"sha": sha, "value": statistics.median(r["value"] for r in rs),
                        "n": sum(int(r.get("n") or 1) for r in rs), "at": max(r.get("at", "") for r in rs),
                        "unit": rs[-1].get("unit"), "better": rs[-1].get("better", "lower"),
                        **({"cmd": rs[-1]["cmd"]} if rs[-1].get("cmd") else {}),
                        **({"suite": rs[-1]["suite"]} if rs[-1].get("suite") else {})})
        out[key] = pts
    return out


def trend(rows: list[dict], order: list[str], mclass: str, now: str, subjects: dict[str, str] | None = None) -> dict:
    """perf-trend/v1 for every metric (pure), with each change's PR when the commit subject names one."""
    subjects = subjects or {}
    out = {"schema": TREND_SCHEMA, "generated_at": now, "source": "mainline-bench", "class": mclass, "rows": {}}
    for key, pts in sorted(series(rows, order).items()):
        better = pts[-1]["better"]
        rec = cp.trend([{"sha": p["sha"], "at": p["at"], "value": p["value"]} for p in pts],
                       higher_is_worse=better != "higher")
        for c in rec["changes"]:
            m = PR_RE.search(subjects.get(c.get("sha") or "", ""))
            if m:
                c["pr"] = int(m.group(1))
        out["rows"][key] = {"unit": pts[-1]["unit"], "better": better,
                            **({"cmd": pts[-1]["cmd"]} if pts[-1].get("cmd") else {}), **rec}
    return out


def alarms(trend_doc: dict, handled: set[str], order: list[str]) -> list[dict]:
    """The regressions to bisect (pure): a change of kind regression whose window's bad end is measured (the series
    holds a point past the window), not handled already (key@sha). Newest first."""
    pos = {sha: i for i, sha in enumerate(order)}
    out = []
    for key, rec in trend_doc.get("rows", {}).items():
        pts = rec.get("points") or []
        for c in rec.get("changes") or []:
            if c["kind"] != cp.REGRESSION or f"{key}@{c['sha']}" in handled:
                continue
            if c["index"] + cp.WINDOW_SLACK + 1 >= len(pts):
                continue
            good, bad = c["window"]
            if good not in pos or bad not in pos:
                continue
            out.append({"key": key, "sha": c["sha"], "window": [good, bad], "before": c["before"],
                        "after": c["after"], "rel": c["rel"], "sigma": c["sigma"], "unit": rec.get("unit"),
                        "better": rec.get("better"), "commits": pos[bad] - pos[good],
                        **({"cmd": rec["cmd"]} if rec.get("cmd") else {})})
    return sorted(out, key=lambda x: -pos[x["sha"]])


def cmd_detect(a) -> int:
    order = [ln.split()[0] for ln in Path(a.order).read_text().splitlines() if ln.strip()]
    subjects = {ln.split(None, 1)[0]: (ln.split(None, 1)[1] if " " in ln.strip() else "")
                for ln in Path(a.order).read_text().splitlines() if ln.strip()}
    mclass = machine_class() if a.mclass in ("", "auto") else a.mclass
    today = dt.datetime.now(dt.timezone.utc).date()
    rows = history(a.source or base(), mclass, a.days, today)
    doc = trend(rows, order, mclass, utc(), subjects)
    culprits = json.loads(read_text(a.source or base(), f"{PREFIX}/{mclass}/culprits.json") or "[]")
    handled = handled_alarms(culprits, dt.datetime.now(dt.timezone.utc))
    found = alarms(doc, handled, order)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "trend.json").write_text(json.dumps(doc, sort_keys=True))
    (out / "alarms.json").write_text(json.dumps(found, indent=1))
    wins = sum(1 for r in doc["rows"].values() for c in r["changes"] if c["kind"] == cp.WIN)
    regs = sum(1 for r in doc["rows"].values() for c in r["changes"] if c["kind"] == cp.REGRESSION)
    print(f"mainline-bench: {len(doc['rows'])} metrics, {len(rows)} rows; changes: {wins} wins, {regs} regressions; "
          f"{len(found)} to bisect")
    return 0


# ---------- culprits.json ----------
# One list, newest last: {"alarm": "bench/metric@sha", "status": "bisecting" | "culprit" | "within noise" | "unresolved"
# | "unmeasured", "at", "result", "nominee"?}. An alarm is handled once it has a result, or while a bisect of it is
# younger than BISECT_HOLD_H (a bisect job that died is tried again after that). Entries are kept CULPRITS_KEEP_D days.
BISECT_HOLD_H = 6
CULPRITS_KEEP_D = 30


def handled_alarms(culprits: list, now: dt.datetime) -> set[str]:
    out = set()
    for c in culprits if isinstance(culprits, list) else []:
        if not isinstance(c, dict) or not c.get("alarm"):
            continue
        if c.get("status") != "bisecting":
            out.add(c["alarm"])
            continue
        try:
            at = dt.datetime.fromisoformat(str(c.get("at")).replace("Z", "+00:00"))
        except ValueError:
            continue
        if now - at < dt.timedelta(hours=BISECT_HOLD_H):
            out.add(c["alarm"])
    return out


def merge_culprits(old: list, new: list, now: dt.datetime) -> list:
    """old + new (pure): a new entry replaces an older one of its alarm; entries older than CULPRITS_KEEP_D go."""
    keep = now - dt.timedelta(days=CULPRITS_KEEP_D)
    by = {}
    for c in [*(old if isinstance(old, list) else []), *new]:
        if not isinstance(c, dict) or not c.get("alarm"):
            continue
        try:
            at = dt.datetime.fromisoformat(str(c.get("at")).replace("Z", "+00:00"))
        except ValueError:
            continue
        if at >= keep:
            by.pop(c["alarm"], None)
            by[c["alarm"]] = c
    return list(by.values())


def cmd_mark_bisecting(a) -> int:
    found = json.loads(Path(a.alarms).read_text())[: a.limit]
    now = dt.datetime.now(dt.timezone.utc)
    old = json.loads(read_text(a.source or base(), f"{PREFIX}/{a.mclass}/culprits.json") or "[]")
    new = [{"alarm": f"{x['key']}@{x['sha']}", "status": "bisecting", "at": utc(), "window": x["window"],
            "before": x["before"], "after": x["after"], "rel": x["rel"]} for x in found]
    Path(a.out).write_text(json.dumps(merge_culprits(old, new, now), indent=1))
    return 0


def cmd_publish(a) -> int:
    now = dt.datetime.now(dt.timezone.utc)
    new = []
    for p in sorted(Path(a.results).glob("*.json")) if Path(a.results).is_dir() else []:
        try:
            r = json.loads(p.read_text())
        except ValueError:
            continue
        verdict = (r.get("result") or {}).get("verdict") or "unmeasured"
        new.append({"alarm": r["alarm"], "status": verdict, "at": r.get("at") or utc(), "result": r.get("result"),
                    **({"nominee": r["nominee"]} if r.get("nominee") else {})})
        n = r.get("nominee") or {}
        print(f"mainline-bench: {r['alarm']}: {verdict}" + (f": #{n.get('pr')} {n.get('subject', '')}" if n else ""))
    old = json.loads(read_text(a.source or base(), f"{PREFIX}/{a.mclass}/culprits.json") or "[]")
    Path(a.out).write_text(json.dumps(merge_culprits(old, new, now), indent=1))
    return 0


# ---------- bisect ----------

class Worktrees:
    """One detached worktree per commit under a temp folder, set up once (the suite or area's `setup`)."""

    def __init__(self, repo: Path, setup: str = ""):
        self.repo, self.setup, self.dir = repo, setup, Path(tempfile.mkdtemp(prefix="mainline-bisect-"))
        self.made: dict[str, Path | None] = {}

    def at(self, sha: str) -> Path | None:
        if sha not in self.made:
            path = self.dir / sha[:12]
            ok = subprocess.run(["git", "-C", str(self.repo), "worktree", "add", "--detach", str(path), sha],
                                capture_output=True).returncode == 0
            if ok and self.setup:
                ok = subprocess.run(["bash", "-c", self.setup], cwd=path, capture_output=True).returncode == 0
            self.made[sha] = path if ok else None
        return self.made[sha]

    def close(self):
        for path in self.made.values():
            if path:
                subprocess.run(["git", "-C", str(self.repo), "worktree", "remove", "--force", str(path)],
                               capture_output=True)
        shutil.rmtree(self.dir, ignore_errors=True)


def measure_fn(alarm: dict, trees: Worktrees, timeout: float, registry: Path | None = None):
    """measure(sha) -> one run of the alarm's metric at sha, or None (the commit lacks the bench, or it failed)."""
    from benchlib import relevance
    bench, metric = alarm["key"].split("/", 1)

    def measure(sha):
        root = trees.at(sha)
        if root is None:
            return None
        if bench.startswith("area:"):
            if not alarm.get("cmd"):
                return None
            status, seconds, _, _ = relevance._measure(alarm["cmd"], timeout, root)
            return seconds if status == relevance.OK else None
        suite = next((s for s in load_registry(registry or root / "scripts/cmux-next/mainline-bench.json")
                      if "suite:" + s["name"] == bench), None)
        if suite is None:
            return None
        lines, _ = run_suite(suite, root, timeout)
        vals = [r["value"] for r in suite_rows(suite, lines, sha, "", "") if r["metric"] == metric]
        return vals[0] if vals else None
    return measure


def nominee(result: dict, alarm: dict, subject: str) -> dict:
    """What culprit_revert.py (cmuxterm-hq tools/fleet-reconcilers) takes (pure), perf-cron.py's culprit_nominee
    shape: one commit, its PR, the row before and after, and the row's noise band as its floor."""
    m = PR_RE.search(subject or "")
    return {"kind": "perf", "source": "mainline-bench", "alarm": f"{alarm['key']}@{alarm['sha']}",
            "sha": result["culprit"], "pr": int(m.group(1)) if m else None, "subject": subject,
            "parent": result.get("parent"), "steps": result.get("steps"),
            "rows": [{"name": alarm["key"], "ref": alarm["before"], "value": result.get("value", alarm["after"]),
                      "floor": cp.K_SIGMA * alarm["sigma"], "unit": alarm.get("unit")}]}


def cmd_bisect(a) -> int:
    pb_spec = importlib.util.spec_from_file_location("perf_bisect", HERE / "perf_bisect.py")
    pb = importlib.util.module_from_spec(pb_spec)
    pb_spec.loader.exec_module(pb)
    alarm = json.loads(Path(a.alarm).read_text())
    repo = Path(a.repo).resolve()
    good, bad = alarm["window"]
    commits = [good] + subprocess.run(["git", "-C", str(repo), "rev-list", "--first-parent", "--reverse",
                                       f"{good}..{bad}"], capture_output=True, text=True).stdout.split()
    trees = Worktrees(repo, a.setup or "")
    try:
        result = pb.replay(commits, measure_fn(alarm, trees, a.timeout, Path(a.suites) if a.suites else None), floor=0.0, runs=a.runs,
                           max_runs=a.max_runs, log=lambda s: print("bisect:", s, flush=True))
    finally:
        trees.close()
    out = {"alarm": f"{alarm['key']}@{alarm['sha']}", "result": {k: v for k, v in result.items() if k != "probes"},
           "at": utc()}
    if result.get("verdict") == "culprit":
        subject = subprocess.run(["git", "-C", str(repo), "log", "-1", "--format=%s", result["culprit"]],
                                 capture_output=True, text=True).stdout.strip()
        out["nominee"] = nominee(result, alarm, subject)
    Path(a.out).write_text(json.dumps(out, indent=1))
    print(f"mainline-bench: bisect {out['alarm']}: {result.get('verdict')} "
          f"{(out.get('nominee') or {}).get('pr') or ''}")
    return 0


# ---------- backfill ----------

def backfill_plan(order: list[tuple[str, str]], have: set[str], days: int, every_h: float, now: dt.datetime) -> list[str]:
    """The commits a backfill measures (pure): the first-parent commits of the last `days` days, one per `every_h`
    hours of commit time (the newest in each slot), skipping commits already measured. order: (sha, ISO commit time)."""
    since = now - dt.timedelta(days=days)
    slots: dict[int, str] = {}
    for sha, at in order:
        t = dt.datetime.fromisoformat(at.replace("Z", "+00:00"))
        if t < since:
            continue
        slots[int((t - since).total_seconds() // (every_h * 3600))] = sha
    return [sha for _, sha in sorted(slots.items()) if sha not in have]


def cmd_backfill_plan(a) -> int:
    order = []
    for ln in Path(a.order).read_text().splitlines():
        parts = ln.split()
        if len(parts) >= 2 and SHA_RE.match(parts[0]):
            order.append((parts[0], parts[1]))
    mclass = machine_class() if a.mclass in ("", "auto") else a.mclass
    now = dt.datetime.now(dt.timezone.utc)
    have = {r["sha"] for r in history(a.have or base(), mclass, a.days + 1, now.date())} if not a.no_have else set()
    shas = backfill_plan(order, have, a.days, a.every, now)
    print(json.dumps(shas))
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="mainline-bench.py", description=__doc__.split("\n\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("measure")
    m.add_argument("--out", required=True)
    m.add_argument("--sha", default="")
    m.add_argument("--root", default=str(ROOT))
    m.add_argument("--repeats", type=int, default=REPEATS)
    m.add_argument("--timeout", type=float, default=300)
    m.add_argument("--areas", default="")
    m.add_argument("--no-areas", action="store_true")
    m.add_argument("--suites", default="")
    m.add_argument("--only", default="")
    s = sub.add_parser("store")
    s.add_argument("--rows", required=True)
    s.add_argument("--into", required=True)
    s.add_argument("--from", dest="source", default="")
    d = sub.add_parser("detect")
    d.add_argument("--from", dest="source", default="")
    d.add_argument("--order", required=True)
    d.add_argument("--out", required=True)
    d.add_argument("--days", type=int, default=HISTORY_DAYS)
    d.add_argument("--class", dest="mclass", default="")
    b = sub.add_parser("bisect")
    b.add_argument("--alarm", required=True)
    b.add_argument("--repo", default=str(ROOT))
    b.add_argument("--out", required=True)
    b.add_argument("--runs", type=int, default=3)
    b.add_argument("--max-runs", type=int, default=7)
    b.add_argument("--timeout", type=float, default=300)
    b.add_argument("--setup", default="", help="bash run once in each commit's worktree (dependencies)")
    b.add_argument("--suites", default="", help="the registry to read suites from (default: each commit's own)")
    mk = sub.add_parser("mark-bisecting")
    mk.add_argument("--alarms", required=True)
    mk.add_argument("--class", dest="mclass", required=True)
    mk.add_argument("--limit", type=int, default=2)
    mk.add_argument("--out", required=True)
    mk.add_argument("--from", dest="source", default="")
    pu = sub.add_parser("publish")
    pu.add_argument("--results", required=True)
    pu.add_argument("--class", dest="mclass", required=True)
    pu.add_argument("--out", required=True)
    pu.add_argument("--from", dest="source", default="")
    f = sub.add_parser("backfill-plan")
    f.add_argument("--order", required=True, help="lines: SHA ISO-commit-time")
    f.add_argument("--days", type=int, default=7)
    f.add_argument("--every", type=float, default=6, help="hours of commit time per measured commit")
    f.add_argument("--have", default="")
    f.add_argument("--no-have", action="store_true")
    f.add_argument("--class", dest="mclass", default="")
    a = p.parse_args(argv)
    return {"measure": cmd_measure, "store": cmd_store, "detect": cmd_detect, "bisect": cmd_bisect,
            "backfill-plan": cmd_backfill_plan, "mark-bisecting": cmd_mark_bisecting, "publish": cmd_publish}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
