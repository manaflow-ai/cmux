#!/usr/bin/env python3
"""github.com git fetches per job of one nightly run, and the run's total.

    python3 scripts/ci/nightly_fetch_total.py RUN_ID [--repo manaflow-ai/cmux]
    python3 scripts/ci/nightly_fetch_total.py --logs DIR      (saved job logs, one <name>.log each)

Leo's checkout-429 order: a nightly makes 0 github.com git fetches. A job's count is the larger of
the git "From https://github.com/..." lines in its log (one per fetch that brought objects: checkout,
submodules, shim fallbacks) and the largest "github.com git fetches this job: N" a fleet shim or
scripts/ci/nightly-source.sh printed. The last line is the one grep:

    github.com git fetches this run: N

The line before it counts the jobs whose runner had no ready cmux git mirror (the mirror step printed "no ready cmux
mirror on this host", so the job's checkout came from github.com): the runner class behind those fetches, by label.

    jobs on a runner with no ready cmux mirror this run: N
"""
from __future__ import annotations

import argparse
import concurrent.futures
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_pages  # noqa: E402
import glaeda_log  # noqa: E402

FROM_GITHUB = re.compile(r"^\S*\s*From https://github\.com/", re.M)
STATED = re.compile(r"github\.com git fetches this job: (\d+)")
# The mirror step's own output, never its echoed source (a step's script lines are echoed with \x1b[36;1m).
NO_MIRROR = re.compile(r"^(?!.*\x1b\[36;1m).*no ready cmux mirror on this host", re.M)


def count(log: str) -> int:
    stated = [int(n) for n in STATED.findall(log)]
    return max([len(FROM_GITHUB.findall(log)), *stated])


def no_mirror(log: str) -> bool:
    """Whether the job's mirror step found no ready cmux mirror on its runner."""
    return NO_MIRROR.search(log) is not None


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], check=True, capture_output=True, text=True).stdout


def run_logs(repo: str, run: str):
    eligible = [
        job for job in gh_pages.items(gh_pages.gh_json, f"repos/{repo}/actions/runs/{run}/jobs?filter=latest")
        if job.get("conclusion") not in (None, "skipped")
    ]

    def _read_job(job: dict) -> tuple[str, str | None]:
        # this host's glaeda-gh keeps job logs: no API read for one its daemon saw
        log = glaeda_log.cached_job_log(repo, job["id"])
        if log is None:
            try:
                log = gh("api", f"repos/{repo}/actions/jobs/{job['id']}/logs")
            except subprocess.CalledProcessError:
                return job["name"], None
        return job["name"], log

    if len(eligible) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(eligible))) as pool:
            futs = [pool.submit(_read_job, job) for job in eligible]
            for fut in futs:
                yield fut.result()
    else:
        for job in eligible:
            yield _read_job(job)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("run", nargs="?")
    parser.add_argument("--repo", default="manaflow-ai/cmux")
    parser.add_argument("--logs", type=Path)
    args = parser.parse_args(argv)
    if args.logs:
        jobs = ((p.stem, p.read_text(errors="replace")) for p in sorted(args.logs.glob("*.log")))
    elif args.run:
        jobs = run_logs(args.repo, args.run)
    else:
        parser.error("give a RUN_ID or --logs DIR")
    total = unread = missed = 0
    for name, log in jobs:
        if log is None:
            unread += 1
            print(f"{'?':>3}  {name} (log unreadable)")
            continue
        n = count(log)
        total += n
        miss = no_mirror(log)
        missed += miss
        print(f"{n:>3}  {name}" + ("  (no ready cmux mirror)" if miss else ""))
    suffix = f" ({unread} job logs unreadable)" if unread else ""
    print(f"jobs on a runner with no ready cmux mirror this run: {missed}{suffix}")
    print(f"github.com git fetches this run: {total}{suffix}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
