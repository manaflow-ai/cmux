"""Import a bounded local HTTP stall probe of a supplied Git transport module."""
from __future__ import annotations

import json
import math
from pathlib import Path
import re

from benchlib.bench import Bench, BenchError


class GitHttpStall(Bench):
    name = "git-http-stall"
    summary = "Observed Git HTTP stall duration and abort versus outer-deadline outcome"
    units = "ms"
    owner = "network transport tooling"
    hosts = ("anywhere",)
    harness = "scripts/measure/git-http-stall.py"
    version = "1"

    def run(self, ctx):
        raise BenchError("Run the harness on Linux, then use --import RECEIPT --build sha:SOURCE_SHA")

    def ingest(self, ctx, path):
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        if (data.get("valid") is not True or data.get("requests", 0) < 1
                or not re.fullmatch(r"[0-9a-f]{64}", data.get("module_sha256", ""))
                or not re.fullmatch(r"[0-9a-f]{40}", data.get("source_sha", ""))
                or ctx.build.get("sha") != data["source_sha"]):
            raise BenchError("Incomplete probe or source identity does not match --build")
        seconds = data.get("seconds")
        if not isinstance(seconds, (int, float)) or not math.isfinite(seconds) or seconds <= 0:
            raise BenchError("Missing observed duration")
        outcome = data.get("outcome")
        if (data.get("wall_seconds") != 75
                or (outcome == "git_exit" and not (data.get("low_speed_abort") is True
                                                 and data.get("returncode", 0) != 0))
                or outcome not in ("git_exit", "outer_deadline")
                or data.get("expected") != {"git_exit": "abort", "outer_deadline": "deadline"}.get(outcome)):
            raise BenchError("Probe did not observe a low-speed abort or an outer deadline")
        # A deadline is censored, never a successful Git completion or a zero.
        ctx.row("stall_wait", seconds * 1000, "ms", better="none", labels={"outcome": outcome})


BENCH = GitHttpStall()
