#!/usr/bin/env python3
"""Hand run N+1's unsigned Release app from the compile-only guest job to nightly-next-one on the same Mac.

    nightly_prebuild.py gate     the prebuild job: skip itself (LEFT_SLOT=1) when nightly-next-one has already passed its take step
    nightly_prebuild.py pack     the prebuild job: pack build-universal's products into the handoff archive
    nightly_prebuild.py install  nightly-next-one: move the unpacked app into build-universal once that is cleared
    nightly_prebuild.py take     nightly-next-one: wait, bounded, for the archive, download and unpack it (hit=true) or compile itself (hit=false)

Why: nightly-next-one held its signing Mac for 31-35 min per run, 560 s of it compiling and 284 s bundling the tui client
(run 46210843601). Leo, 2026-11-25: "the publishing notarizing step, like that doesn't need to take over the entire
machine ... Just keep the train going like 24/7, constantly." Leo, 2026-11-12, against splitting a job across Macs: "Why
isn't it just like the single machine does the thing end to end?" So the compile runs on the same Mac, as the
non-admin guest user that cannot reach the signing keys, while the previous run signs.

Every wait here is a PATCH (root fix: a compile-only runner class with its own reserved units, so a guest job never
queues behind a signer); each ends in the same fallback, nightly-next-one compiling itself. Nothing here cancels a run.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
from github_refusal import describe  # noqa: E402

CONSUMER_JOB = "nightly-next-one"
PREBUILD_JOB = "nightly-next-prebuild"
# The same compile on the nightly pool, off every signer (nightly-next-one needs it, so it has ended when the take runs).
# Leo, 2026-12-08: "literally the 80 seconds we need the trust for, we go there. the build the compile whatever we can just
# build on anything and everything and just keep building shit".
BUILD_JOB = "nightly-next-build"
TAKE_STEP = "Take the prebuilt app"
PRODUCTS = Path("build-universal/Build/Products/Release")
# The unpacked app waits here: the step after "Start Release DerivedData empty" moves it into PRODUCTS, because that step
# clears build-universal.
STAGING = Path("prebuilt-app-staging")
# PATCH (root fix: a start signal from the guest runner instead of a clock): a guest job that has not started this long
# after nightly-next-one reached its take step is not coming; compile here.
START_WAIT_SECONDS = 90
# PATCH (root fix: the same): the longest a started prebuild may take before nightly-next-one compiles itself. The
# compile alone is 560 s plus the tui bundle 284 s.
RUN_WAIT_SECONDS = 25 * 60
# The shared downloader gives mandatory artifacts much longer retries. This optional transfer normally takes seconds
# (see download-run-artifact.py) and must leave time for the signer to compile if it stalls.
DOWNLOAD_WAIT_SECONDS = 120
POLL_SECONDS = 15


def artifact_name(run_id: str) -> str:
    return f"cmux-nightly-prebuilt-app-{run_id}"


Fetch = Callable[[str], dict]


def api_fetch(path: str) -> dict:
    request = urllib.request.Request(
        os.environ.get("GITHUB_API_URL", "https://api.github.com") + path,
        headers={"Authorization": f"Bearer {os.environ['GH_TOKEN']}", "Accept": "application/vnd.github+json"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:  # noqa: S310 - the GitHub API
        return json.load(response)


def jobs(fetch: Fetch, repo: str, run_id: str) -> dict[str, dict]:
    data = fetch(f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100&filter=latest")
    return {job["name"]: job for job in data.get("jobs", [])}


def consumer_passed_take(job: dict | None) -> bool:
    """nightly-next-one finished its take step (or never will): a prebuild now could only be wasted."""
    if job is None:
        return False
    if job.get("status") == "completed":
        return True
    return any(step.get("name") == TAKE_STEP and step.get("status") == "completed" for step in job.get("steps", []))


def gate(fetch: Fetch, repo: str, run_id: str) -> str:
    """'skip' when the consumer already passed its take step, else 'go'."""
    try:
        found = jobs(fetch, repo, run_id)
    except Exception as error:  # noqa: BLE001 - PATCH: an unreadable API means build; a wasted compile is cheaper than a lost one
        # Name the refusal (a spent github.token bucket answers 403 even with actions: read), never swallow it.
        print(f"::warning title=nightly prebuild::the jobs read failed, building anyway: {describe(error)}", file=sys.stderr)
        return "go"
    return "skip" if consumer_passed_take(found.get(CONSUMER_JOB)) else "go"


def has_artifact(fetch: Fetch, repo: str, run_id: str) -> bool:
    data = fetch(f"/repos/{repo}/actions/runs/{run_id}/artifacts?name={artifact_name(run_id)}")
    return any(a.get("name") == artifact_name(run_id) and not a.get("expired") for a in data.get("artifacts", []))


def decide(fetch: Fetch, repo: str, run_id: str, waited: float, saw_start: bool) -> tuple[str, bool]:
    """One poll: ('ready'|'wait'|'compile:<why>', saw_start)."""
    try:
        if has_artifact(fetch, repo, run_id):
            return "ready", saw_start
        found = jobs(fetch, repo, run_id)
        job = found.get(BUILD_JOB) if found.get(BUILD_JOB, {}).get("conclusion") != "skipped" else None
        job = job or found.get(PREBUILD_JOB)
    except Exception as error:  # noqa: BLE001
        return f"compile:the API failed ({describe(error)})", saw_start
    if job is None or job.get("conclusion") == "skipped":
        return "compile:no prebuild job in this run", saw_start
    status = job.get("status")
    if status == "completed":
        return f"compile:the prebuild job ended {job.get('conclusion')} without an archive", saw_start
    started = status == "in_progress"
    if not started and waited >= START_WAIT_SECONDS:
        return f"compile:the prebuild job had not started after {int(waited)}s", saw_start
    if waited >= RUN_WAIT_SECONDS:
        return f"compile:the prebuild did not finish within {RUN_WAIT_SECONDS}s", saw_start
    return "wait", saw_start or started


def take_wait(fetch: Fetch, repo: str, run_id: str, sleep=time.sleep, clock=time.monotonic) -> tuple[str, str]:
    start = clock()
    saw_start = False
    while True:
        verdict, saw_start = decide(fetch, repo, run_id, clock() - start, saw_start)
        if verdict == "ready":
            return "ready", ""
        if verdict.startswith("compile:"):
            return "compile", verdict[len("compile:"):]
        sleep(POLL_SECONDS)


def emit(name: str, value: str) -> None:
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as handle:
            handle.write(f"{name}={value}\n")
    print(f"{name}={value}")


def stage_archive(run_id: str, workdir: Path, timeout: float) -> None:
    import nightly_release_product_reuse as reuse

    workdir.mkdir(parents=True, exist_ok=True)
    # Own the downloader's temporary files too so a killed downloader cannot leave a partial archive on the signer.
    with tempfile.TemporaryDirectory(dir=workdir.resolve()) as download:
        subprocess.run(
            [sys.executable, str(Path(__file__).with_name("download-run-artifact.py")),
             "--name", artifact_name(run_id), "--out", download],
            check=True, timeout=timeout, env={**os.environ, "TMPDIR": download},
        )
        reuse.unpack(Path(download) / "cmux-prebuilt-app.tar.gz", STAGING)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="nightly_prebuild.py")
    parser.add_argument("command", choices=("gate", "pack", "take", "install"))
    parser.add_argument("--out", default="prebuilt-app-handoff/cmux-prebuilt-app.tar.gz")
    parser.add_argument("--workdir", default="prebuilt-app-download")
    args = parser.parse_args(argv)
    repo, run_id = os.environ.get("GITHUB_REPOSITORY", ""), os.environ.get("GITHUB_RUN_ID", "")
    if args.command == "gate":
        verdict = gate(api_fetch, repo, run_id)
        if verdict == "skip":
            print("::notice title=nightly prebuild::nightly-next-one already compiles this run itself; skipping the prebuild")
            with open(os.environ["GITHUB_ENV"], "a") as handle:
                handle.write("LEFT_SLOT=1\n")
        return 0
    if args.command == "install":
        PRODUCTS.parent.mkdir(parents=True, exist_ok=True)
        if PRODUCTS.exists():
            shutil.rmtree(PRODUCTS)  # a kept build tree leaves dSYMs and package products here: replace it whole, never merge
        STAGING.rename(PRODUCTS)
        return 0
    import nightly_release_product_reuse as reuse

    if args.command == "pack":
        outputs = reuse.pack(PRODUCTS, Path(args.out))
        if not outputs["archive"]:
            print(f"::error title=nightly prebuild::{outputs['reason']}")
            return 1
        return 0
    shutil.rmtree(STAGING, ignore_errors=True)  # a cancelled run's leftover would make install's rename fail
    deadline = time.monotonic() + RUN_WAIT_SECONDS
    verdict, why = take_wait(api_fetch, repo, run_id)
    if verdict == "ready":
        timeout = min(DOWNLOAD_WAIT_SECONDS, deadline - time.monotonic())
        try:
            if timeout <= 0:
                raise reuse.reuse.Miss("the handoff wait ended before downloading the archive")
            stage_archive(run_id, Path(args.workdir), timeout)
        except subprocess.TimeoutExpired:
            verdict, why = "compile", f"downloading the archive timed out after {timeout:.0f}s"
        except subprocess.CalledProcessError as error:
            verdict, why = "compile", f"downloading the archive exited {error.returncode}"
        except (OSError, reuse.reuse.Miss) as miss:
            verdict, why = "compile", str(miss)
    if verdict == "ready":
        print("::notice title=nightly prebuild::using the app compiled while the previous run signed")
        emit("hit", "true")
        with open(os.environ["GITHUB_ENV"], "a") as handle:
            handle.write("CMUX_PREBUILT_APP=1\n")
    else:
        print(f"::notice title=nightly prebuild::compiling here: {why}")
        emit("hit", "false")
    return 0


if __name__ == "__main__":
    sys.exit(main())
