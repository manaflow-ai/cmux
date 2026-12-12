"""Import a confirmed Nightly publication timing from the offline harness."""
from __future__ import annotations

import json
import math
import re
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context


class NightlyPublicationClock(Bench):
    name = "nightly-publication-clock"
    summary = "Workflow creation to confirmed public arm64 Nightly appcast write"
    units = "s"
    owner = "Nightly publication"
    hosts = ("anywhere",)
    harness = "scripts/measure/nightly-publication-clock.py"
    version = "1"

    def run(self, ctx: Context) -> None:
        raise BenchError(f"save a single-run report from {self.harness}, then pass --import PATH")

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            report = json.loads(path.read_text(encoding="utf-8"))
            build = report["build"]
            source = report["source_sha"]
            seconds = report["workflow_to_feed_seconds"]
            if not isinstance(build, str) or not re.fullmatch(r"[0-9]+", build):
                raise ValueError("invalid build number")
            if not isinstance(source, str) or not re.fullmatch(r"[a-f0-9]{40}", source):
                raise ValueError("invalid published source SHA")
            if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < 0:
                raise ValueError("invalid publication duration")
            receipt = report["job_url"]
            if not isinstance(receipt, str) or not re.fullmatch(
                r"https://github\.com/manaflow-ai/cmux/actions/runs/[0-9]+/job/[0-9]+", receipt
            ):
                raise ValueError("invalid publication job URL")
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise BenchError(f"{path}: expected a single-run publication report: {error}") from error
        ctx.build.update(channel="nightly", version=build, sha=source)
        ctx.notes.append(f"Publication job: {receipt}")
        ctx.row("workflow_to_feed", seconds, "s")


BENCH = NightlyPublicationClock()
