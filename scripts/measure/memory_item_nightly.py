#!/usr/bin/env python3
"""What a hibernated item costs acpmux and cmux-tui, once a day: today's build against the one of the last run.

Leo, 2026-11-22 (ask-5b56389121): "i also want us to keep pursuing the ability to have infinite tabs and
workspaces and s*** without getting starved of cpu/ram". This was the step `memory-per-item` of every base leg and
post-merge batch. It built both sides there (25 min), needed about 70 minutes of its 50, and gave no verdict.

Nothing is built here: the `cmux-tui artifacts` workflow publishes the Linux binaries of nearly every commit
(files.cmux.com/cmux-tui/<commit>/, sha256 in its manifest.json), the ones users run. Both sides run in turn on this one
machine, REPEAT times each, through infinite-items.py, and memory_gate.py judges.

    memory_item_nightly.py [--repeat 3] [--counts 100] [--since ISO | --base SHA] [--head SHA] [--enforce]
    memory_item_nightly.py --self --repeat 5     the newest build against itself: the spread a verdict has to beat

--since: the base is the newest published commit up to that time (the workflow passes the last good run's, so a missed
day is covered by the next). Exit 0: flat, or grew without --enforce (a warning); 1: grew with --enforce; 2: no data.
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))
import memory_gate  # noqa: E402

BASE_URL = "https://files.cmux.com/cmux-tui"
TARGET = "x86_64-unknown-linux-musl"
# published name -> the name the harness and the daemons look for (cmux-tui runs its hosts from the file beside it)
BINARIES = {"cmux-tui-acpmux": "acpmux", "cmux-tui": "cmux-tui", "cmux-tui-host": "cmux-tui-host"}
AGENT = {"User-Agent": "memory-item-nightly/1"}  # the CDN refuses Python's default one with a 403
METRIC = "infinite_items.n*.mb_per_item"


class NoData(Exception):
    pass


def get(url: str, headers: dict | None = None, tries: int = 4) -> bytes | None:
    """The body, None for a 404 (an object that is not there), NoData when it is refused or never answers."""
    last: object = None
    for attempt in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers={**AGENT, **(headers or {})}), timeout=120) as r:
                return r.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None
            last = error
        except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
            last = error
        time.sleep(2 ** attempt)  # sleep-ok: the backoff between two tries of one download
    raise NoData(f"{url}: {last}")


def commits(repo: str, until: str | None, auth: str | None) -> list[str]:
    """The newest commits of feat-cmux-next that touch cmux-tui/, newest first, up to `until`."""
    url = f"https://api.github.com/repos/{repo}/commits?sha=feat-cmux-next&path=cmux-tui&per_page=50"
    if until:
        url += f"&until={until}"
    body = get(url, {"Authorization": f"Bearer {auth}"} if auth else {})
    if body is None:
        raise NoData(f"GitHub lists no commits of {repo}")
    return [c["sha"] for c in json.loads(body)]


def manifest(sha: str) -> dict | None:
    """{published name: sha256} of a commit whose three Linux binaries are published, else None."""
    body = get(f"{BASE_URL}/{sha}/manifest.json")
    if body is None:
        return None
    binaries = json.loads(body).get("binaries") or {}
    found = {name: binaries.get(f"{name}-{TARGET}") for name in BINARIES}
    return found if all(found.values()) else None


def newest_published(shas: list[str], lookup=manifest) -> str:
    for sha in shas:
        if lookup(sha):
            return sha
    raise NoData(f"none of {len(shas)} commits has published Linux binaries")


def fetch(sha: str, into: Path) -> Path:
    sums = manifest(sha)
    if not sums:
        raise NoData(f"{sha[:12]} has no published Linux binaries")
    into.mkdir(parents=True)
    for name, local in BINARIES.items():
        body = get(f"{BASE_URL}/{sha}/{name}-{TARGET}")
        if body is None or hashlib.sha256(body).hexdigest() != sums[name]:
            raise NoData(f"{name} of {sha[:12]} is not the file its manifest names")
        (into / local).write_bytes(body)
        (into / local).chmod(0o755)
    return into


def measure(arms: dict[str, Path], repeat: int, counts: str, days: int, extra: list[str], log: Path) -> None:
    """The arms in turn, so a slow stretch of the machine hits both; every line goes to stdout and to `log`."""
    harness = Path(__file__).resolve().parent / "infinite-items.py"
    with log.open("w") as out:
        for i in range(1, repeat + 1):
            for arm, folder in arms.items():
                proc = subprocess.Popen(
                    [sys.executable, str(harness), "--acpmux", str(folder / "acpmux"), "--tui", str(folder / "cmux-tui"),
                     "--counts", counts, "--days", str(days), *extra],
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
                for line in proc.stdout:
                    line = f"{arm} r{i} {line}"
                    out.write(line)
                    print(line, end="", flush=True)
                if proc.wait():
                    print(f"::warning title=memory per item::{arm} r{i} ended {proc.returncode}", flush=True)


def report(log: Path, before: str, after: str, tolerance: float, floor: float, enforce: bool, itself: bool) -> int:
    with log.open(errors="replace") as lines:
        state, judged = memory_gate.verdict(memory_gate.parse(lines), METRIC, tolerance, floor)
    text = memory_gate.render(state, judged, True)
    title = f"### Memory per hibernated item: `{before[:12]}` against `{after[:12]}`" + (" (one build against itself)" if itself else "")
    print(f"{title}\n\n{text}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            summary.write(f"{title}\n\n{text}\n")
    if state == "no-data":
        return 2
    if state == "grew":
        level = "error" if enforce else "warning"
        print(f"::{level} title=memory per item grew::a hibernated item costs more at {after[:12]} than at {before[:12]}; find "
              f"the commit with python3 scripts/measure/memory_bisect.py --good {before} --bad {after}")
        return 1 if enforce else 0
    return 0


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY") or "manaflow-ai/cmux")
    p.add_argument("--head", help="commit (default: the newest published one)")
    p.add_argument("--base", help="commit (default: the newest published one up to --since)")
    p.add_argument("--since", help="ISO time (default: 24 h ago)")
    p.add_argument("--self", dest="itself", action="store_true", help="the head against itself")
    p.add_argument("--repeat", type=int, default=3)
    p.add_argument("--counts", default="100")
    p.add_argument("--days", type=int, default=1)
    p.add_argument("--tolerance", type=float, default=0.10)
    p.add_argument("--floor-mb", type=float, default=0.05)
    p.add_argument("--enforce", action="store_true", help="growth fails the run instead of warning")
    p.add_argument("extra", nargs="*", help="arguments for infinite-items.py, after --")
    args = p.parse_args(argv)
    auth = os.environ.get("GH_TOKEN")
    try:
        head = args.head or newest_published(commits(args.repo, None, auth))
        day_ago = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=24)
        base = head if args.itself else args.base or newest_published(
            commits(args.repo, args.since or day_ago.strftime("%Y-%m-%dT%H:%M:%SZ"), auth))
        print(f"MEMORY_ITEM base={base} head={head} repeat={args.repeat} counts={args.counts}", flush=True)
        if base == head and not args.itself:
            print("MEMORY_GATE verdict=flat (no newer published build than the base: nothing to measure)")
            return 0
        with tempfile.TemporaryDirectory(prefix="memory-item-") as tmp:
            after = fetch(head, Path(tmp) / "after")
            before = after if base == head else fetch(base, Path(tmp) / "before")
            log = Path(tmp) / "log"
            measure({"BEFORE": before, "AFTER": after}, args.repeat, args.counts, args.days, args.extra, log)
            return report(log, base, head, args.tolerance, args.floor_mb, args.enforce, args.itself)
    except NoData as why:
        print(f"::warning title=memory per item::no data: {why}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
