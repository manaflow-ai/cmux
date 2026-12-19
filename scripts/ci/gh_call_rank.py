#!/usr/bin/env python3
"""Rank the GitHub API callers in recent Actions runs, from their own logs.

Every bash step loads scripts/ci/api_call_log/env.sh, which writes one `gh-call` line per GitHub
API request (and `gh-refused` when gh_budget_wait refuses one) into the job log. This reads
those lines back out of recent runs' log zips and ranks the callers, so the GITHUB_TOKEN drain
(about 13,000 calls an hour of demand on 2026-11-30, against 5,000) is named per workflow, job,
step and endpoint inside CI, instead of a lane pulling job logs one by one through the broker.

  fetch  lists recent completed runs on the given branches and downloads each run's logs zip
         (one call per run, plus one listing call per branch), each into its own empty directory.
  rank   reads every log under a directory and writes the ranking as CSV and markdown.

Which lines are GITHUB_TOKEN's: a job token's fingerprint (`tok=`) differs per job, so it cannot
group them. The bucket can: lines carry X-RateLimit-Reset, and the repository's GITHUB_TOKEN
bucket resets at a fixed offset into the hour. `--github-token-reset EPOCH` (from the job's own
free GET /rate_limit) names that offset; a line whose reset lands within a minute of it, or
whose token fingerprint was seen on such a line in the same log, counts as GITHUB_TOKEN.
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import os
import re
import sys
import urllib.error
import urllib.request
import zipfile
from collections import Counter, defaultdict
from pathlib import Path

API = "https://api.github.com"
# A runner log line: `2026-11-30T10:01:02.1234567Z gh-call\t...`; the prefix may be absent.
MARK = re.compile(r"(gh-call|gh-refused)\t")
REQ = re.compile(r"^(?P<method>[A-Z]+) (?P<path>\S+)(?: (?P<status>\S+))? \[(?P<tag>[^\]\s]+)(?: tok=(?P<tok>[^\]\s]+))?\]$")
NUM = re.compile(r"(?<=/)\d+(?=/|$)")
STEP = re.compile(r"^(?:\d+_)?(?P<step>.+?)\.txt$")
TOLERANCE = 60


def fold(path: str) -> str:
    """Drop the query and fold bare numbers to N (the loggers already fold most ids)."""
    return NUM.sub("N", path.split("?", 1)[0])


def parse_line(line: str) -> dict | None:
    m = MARK.search(line)
    if not m:
        return None
    kind = m.group(1)
    fields = line[m.start():].rstrip("\r\n").split("\t")
    if kind == "gh-call":
        if len(fields) < 9:
            return None
        _, _, workflow, job, resource, _used, _remaining, reset, req = fields[:9]
        status = ""
    else:
        if len(fields) < 7:
            return None
        _, _, workflow, job, status, _scope, req = fields[:7]
        resource, reset = "-", "-"
        if req.startswith("gh "):
            req = req[3:]
    r = REQ.match(req.strip())
    if not r:
        return None
    return {
        "kind": kind,
        "workflow": workflow or "?",
        "job": job or "?",
        "resource": resource,
        "reset": int(reset) if reset.isdigit() else None,
        "method": r.group("method"),
        "path": fold(r.group("path")),
        "status": status or (r.group("status") or ""),
        "tag": r.group("tag"),
        "tok": r.group("tok") or "?",
    }


def near(reset: int, offset: int) -> bool:
    d = (reset - offset) % 3600
    return min(d, 3600 - d) <= TOLERANCE


def read_logs(root: Path):
    """Yield (step, [lines]) for every text log under root; step comes from the file name."""
    for p in sorted(root.rglob("*.txt")):
        if p.is_symlink() or not p.is_file():
            continue
        m = STEP.match(p.name)
        step = m.group("step") if m else p.name
        with p.open(encoding="utf-8", errors="replace") as fh:
            yield p.parent.name, step, fh


def rank(root: Path, github_token_reset: int | None) -> dict[str, Counter]:
    offset = github_token_reset % 3600 if github_token_reset else None
    tables: dict[str, Counter] = defaultdict(Counter)
    for job_dir, step, fh in read_logs(root):
        rows = [r for r in (parse_line(line) for line in fh) if r]
        if not rows:
            continue
        # A token's pool, per log: its fingerprint seen on a line with a reset.
        tok_reset = {}
        for r in rows:
            if r["reset"] and r["resource"] in ("core", "-") and r["tok"] != "?":
                tok_reset.setdefault(r["tok"], r["reset"])
        for r in rows:
            reset = r["reset"] or tok_reset.get(r["tok"])
            pool = f":{(reset % 3600) // 60:02d}" if reset else "unknown"
            if offset is not None and reset:
                gt = near(reset, offset)
            else:
                gt = None
            token = "GITHUB_TOKEN" if gt else ("other" if gt is False else "unknown")
            refused = r["kind"] == "gh-refused"
            call = not refused and "gh-bucket" not in r["tag"]
            where = f"{r['workflow']} / {r['job']}"
            keys = {
                "workflow_job": where,
                "step": f"{where} / {step}",
                "path": f"{r['method']} {r['path']}",
                "tag": r["tag"],
                "pool": pool,
                "token": token,
            }
            for dim, key in keys.items():
                if call:
                    tables[dim][(key, "calls")] += 1
                    if token == "GITHUB_TOKEN":
                        tables[dim][(key, "github_token")] += 1
                if refused:
                    tables[dim][(key, "refused")] += 1
    return tables


def rows_of(tables: dict[str, Counter]):
    for dim in ("workflow_job", "step", "path", "tag", "pool", "token"):
        t = tables.get(dim, Counter())
        keys = {k for k, _ in t}
        ordered = sorted(keys, key=lambda k: (-t[(k, "github_token")], -t[(k, "calls")], -t[(k, "refused")], k))
        for k in ordered:
            yield dim, k, t[(k, "calls")], t[(k, "github_token")], t[(k, "refused")]


def write_csv(tables, out) -> None:
    w = csv.writer(out, lineterminator="\n")
    w.writerow(["dimension", "key", "calls", "github_token_calls", "refused"])
    for row in rows_of(tables):
        w.writerow(row)


def markdown(tables, top: int, note: str = "") -> str:
    out = ["## GitHub API callers in recent runs", ""]
    if note:
        out += [note, ""]
    by_dim = defaultdict(list)
    for dim, k, calls, gt, refused in rows_of(tables):
        by_dim[dim].append((k, calls, gt, refused))
    titles = {
        "workflow_job": "By workflow / job",
        "step": "By workflow / job / step",
        "path": "By endpoint",
        "tag": "By caller kind",
        "pool": "By bucket (reset minute)",
        "token": "By token",
    }
    for dim, title in titles.items():
        rows = by_dim.get(dim, [])
        if not rows:
            continue
        out += [f"### {title}", "", "| key | calls | GITHUB_TOKEN | refused |", "| --- | ---: | ---: | ---: |"]
        for k, calls, gt, refused in rows[:top]:
            out.append(f"| `{k.replace('|', '/')}` | {calls} | {gt} | {refused} |")
        out.append("")
    return "\n".join(out)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):  # the token never follows a redirect
        return None


def _get(url: str, token: str, opener) -> tuple[int, bytes, dict]:
    req = urllib.request.Request(url, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "cmux-gh-call-rank",
    })
    try:
        with opener.open(req, timeout=60) as resp:
            return resp.status, resp.read(), dict(resp.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read() if e.fp else b"", dict(e.headers or {})


def safe_extract(data: bytes, dest: Path) -> int:
    dest.mkdir(parents=True, exist_ok=False)
    base = dest.resolve()
    n = 0
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            target = (base / info.filename).resolve()
            if base not in target.parents:
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with z.open(info) as src, target.open("wb") as dst:
                dst.write(src.read())
            n += 1
    return n


def fetch(repo: str, branches: list[str], runs: int, max_calls: int, out: Path, token: str) -> dict:
    opener = urllib.request.build_opener(_NoRedirect)
    plain = urllib.request.build_opener()
    out.mkdir(parents=True, exist_ok=True)
    calls = 0
    listed = []
    per = max(1, runs // max(1, len(branches)))
    for b in branches:
        if calls >= max_calls:
            break
        status, body, _ = _get(f"{API}/repos/{repo}/actions/runs?branch={b}&status=completed&per_page={per}", token, opener)
        calls += 1
        if status != 200:
            print(f"list {b}: HTTP {status}", file=sys.stderr)
            continue
        listed += [(b, r["id"], r.get("name") or "?") for r in json.loads(body).get("workflow_runs", [])]
    got = 0
    for b, run_id, name in listed:
        if calls >= max_calls:
            print(f"stopped at the {max_calls}-call cap", file=sys.stderr)
            break
        status, body, headers = _get(f"{API}/repos/{repo}/actions/runs/{run_id}/logs", token, opener)
        calls += 1
        loc = headers.get("Location") or headers.get("location")
        if status in (301, 302, 307, 308) and loc:
            try:  # the signed blob URL, no token
                with plain.open(urllib.request.Request(loc, headers={"User-Agent": "cmux-gh-call-rank"}), timeout=120) as r:
                    body = r.read()
            except (urllib.error.URLError, OSError) as e:
                print(f"run {run_id}: blob {e}", file=sys.stderr)
                continue
        elif status != 200:
            print(f"run {run_id} ({name}): HTTP {status}", file=sys.stderr)
            continue
        try:
            safe_extract(body, out / f"run-{run_id}")
            got += 1
        except (zipfile.BadZipFile, FileExistsError) as e:
            print(f"run {run_id}: {e}", file=sys.stderr)
    return {"api_calls": calls, "runs_listed": len(listed), "runs_read": got}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fetch")
    f.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
    f.add_argument("--branch", action="append", default=[])
    f.add_argument("--runs", type=int, default=30)
    f.add_argument("--max-calls", type=int, default=40)
    f.add_argument("--out", type=Path, required=True)
    r = sub.add_parser("rank")
    r.add_argument("logs", type=Path)
    r.add_argument("--github-token-reset", type=int)
    r.add_argument("--csv", type=Path)
    r.add_argument("--markdown", type=Path)
    r.add_argument("--top", type=int, default=15)
    r.add_argument("--note", default="")
    a = ap.parse_args(argv)
    if a.cmd == "fetch":
        token = os.environ.get("RANK_TOKEN", "")
        if not token:
            print("RANK_TOKEN is empty", file=sys.stderr)
            return 2
        print(json.dumps(fetch(a.repo, a.branch or ["main"], a.runs, a.max_calls, a.out, token)))
        return 0
    tables = rank(a.logs, a.github_token_reset)
    if a.csv:
        with a.csv.open("w", encoding="utf-8") as fh:
            write_csv(tables, fh)
    md = markdown(tables, a.top, a.note)
    if a.markdown:
        a.markdown.write_text(md + "\n", encoding="utf-8")
    else:
        print(md)
    return 0


if __name__ == "__main__":
    sys.exit(main())
