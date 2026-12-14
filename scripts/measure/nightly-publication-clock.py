#!/usr/bin/env python3
r"""Measure workflow creation to the first confirmed write of the public arm64 Nightly appcast.

Run with inputs already present in the runner checkout:
    cmux-ci run --repo manaflow-ai/cmux --ref "$REV" --class light --os linux \
      --script scripts/measure/nightly-publication-clock.py --arg="$SOURCE_SHA" \
      --arg="$RUN_RECEIPT" --arg="$JOB_ID" --arg="$JOB_LOG"

Pass the published source SHA, a saved `cmux-gh status run ... --jobs --json`
receipt, and the ID and unmodified log of its publisher job. Pass a second
group via --compare to report the change in seconds. Inputs stay local.
"""
from __future__ import annotations

import argparse
import json
import re
from collections.abc import Iterable
from datetime import datetime, timedelta
from pathlib import Path


RUNS = "https://github.com/manaflow-ai/cmux/actions/runs"
FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
WRITE_STEP = "Upload nightly-next appcasts to R2"
READ_STEP = "Read the live nightly-next feed back"
SHA = re.compile(r"[a-f0-9]{40}")
UTC = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?Z"
LOG_LINE = re.compile(rf"\ufeff?(?P<at>{UTC}) (?P<message>.*)")
WRITE = re.compile(rf"appcast-arm64\.xml: build ([0-9]+) is live at {re.escape(FEED)}")
READ = re.compile(
    rf"{re.escape(FEED)}: newest build ([0-9]+) \(cmux-next\) is live and downloadable; "
    r"the default Nightly app is offered build ([0-9]+)"
)
SOURCE = re.compile(r"  SOURCE_SHA: ([a-f0-9]{40})")


def utc(value: object) -> datetime:
    if not isinstance(value, str) or not re.fullmatch(UTC, value):
        raise ValueError("expected a UTC timestamp")
    # Actions log times have up to seven fractional digits. Keep microseconds.
    return datetime.fromisoformat(value.removesuffix("Z")[:26] + "+00:00")


def positive_id(value: object) -> int:
    if type(value) is not int or value < 1:
        raise ValueError("expected a positive run, attempt, or job ID")
    return value


def publication_log(
    lines: Iterable[str], job_name: str, build: str, source: str, start: datetime, end: datetime
) -> tuple[str, str]:
    writer_source = None
    source_at = None
    written_at = None
    for line in lines:
        fields = line.rstrip("\r\n").split("\t", 2)
        step = None
        if len(fields) == 3:
            job, step, message = fields
            if job != job_name or step not in (WRITE_STEP, READ_STEP):
                continue
        else:
            message = fields[0]
        match = LOG_LINE.fullmatch(message)
        if not match:
            continue
        at, line = match.groups()
        if step in (None, WRITE_STEP):
            source_match = SOURCE.fullmatch(line)
            if source_match:
                writer_source = source_match[1]
                source_at = utc(at)
            write_match = WRITE.fullmatch(line)
            if write_match and write_match[1] == build:
                # The CAS writer stores this SHA as the item's sourceCommit before
                # printing its success line. Its already-current retry prints a different line.
                if writer_source != source:
                    raise ValueError("appcast writer source does not match the requested SHA")
                if written_at:
                    raise ValueError("multiple writes for the same build in this job")
                if source_at is None or not start <= source_at <= utc(at) < end:
                    raise ValueError("appcast write falls outside the publication job")
                written_at = at
        if step in (None, READ_STEP):
            read_match = READ.fullmatch(line)
            if read_match and read_match.groups() == (build, build) and written_at:
                if not utc(written_at) < utc(at) < end:
                    raise ValueError("appcast read-back timestamp falls outside the write-to-job-end window")
                return written_at, at
    raise ValueError("missing an exact appcast write followed by a matching public read-back")


def measure(source: str, receipt_path: str, job_id_arg: str, log_path: str) -> dict:
    if not SHA.fullmatch(source):
        raise ValueError("expected the full published source SHA")
    receipt = json.loads(Path(receipt_path).read_text(encoding="utf-8"))
    if receipt["ok"] is not True:
        raise ValueError("run status receipt did not succeed")
    run = receipt["data"]
    run_id = positive_id(run["id"])
    attempt = positive_id(run["run_attempt"])
    job_id = positive_id(int(job_id_arg))
    run_url = f"{RUNS}/{run_id}"
    job_url = f"{run_url}/job/{job_id}"
    if run["head_branch"] != "nightly-next" or run["html_url"] != run_url or not SHA.fullmatch(run["head_sha"]):
        raise ValueError("expected an exact manaflow-ai/cmux nightly-next run receipt")
    jobs = [job for job in receipt["jobs"] if job["id"] == job_id]
    if len(jobs) != 1 or jobs[0]["html_url"] != job_url or jobs[0]["run_attempt"] != attempt:
        raise ValueError("publisher job does not belong to the exact workflow attempt")
    job = jobs[0]
    created = utc(run["created_at"])
    started = utc(job["started_at"])
    completed = utc(job["completed_at"])
    if not created <= started <= completed:
        raise ValueError("workflow and publisher job timestamps are out of order")
    build = f"{run_id}{attempt:02d}"
    with Path(log_path).open(encoding="utf-8", errors="replace") as log:
        # The job receipt rounds completion to seconds. Its log has finer resolution.
        written_at, read_back_at = publication_log(
            log, job["name"], build, source, started, completed + timedelta(seconds=1)
        )
    return {
        "build": build,
        "source_sha": source,
        "workflow_sha": run["head_sha"],
        "run_id": run_id,
        "run_attempt": attempt,
        "job_id": job_id,
        "job_url": job_url,
        "feed_url": FEED,
        "workflow_created_at": run["created_at"],
        "published_at": written_at,
        "read_back_at": read_back_at,
        "workflow_to_feed_seconds": (utc(written_at) - created).total_seconds(),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("source_sha")
    parser.add_argument("run_receipt")
    parser.add_argument("job_id")
    parser.add_argument("job_log")
    parser.add_argument("--compare", nargs=4, metavar=("SOURCE_SHA", "RUN_RECEIPT", "JOB_ID", "JOB_LOG"))
    args = parser.parse_args()
    try:
        before = measure(args.source_sha, args.run_receipt, args.job_id, args.job_log)
        result = before
        if args.compare:
            after = measure(*args.compare)
            if before["build"] == after["build"]:
                raise ValueError("comparison requires two distinct builds")
            delta = after["workflow_to_feed_seconds"] - before["workflow_to_feed_seconds"]
            result = {"before": before, "after": after, "change_seconds": round(delta, 6)}
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(f"cannot measure publication: {error}")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
