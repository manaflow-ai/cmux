"""RFD 0065 archive start: the same repository through Git and repo-archive-fetch.

The harness publishes a local source once, then runs both arms from that source
for the same number of starts. Archive rows use the fetch command directly, so
``github_bytes=0`` is an observed property of the path rather than a fallback
assumption. The archive JSON includes its manifest creation time, allowing the
freshness target to be measured on a remote store as well as a local one.
"""
from __future__ import annotations

import json
import shlex
import subprocess
import sys
from pathlib import Path

from benchlib.bench import REPO_ROOT, Bench, BenchError, Context

HARNESS = "scripts/measure/repo-archive-start.py"


class RepoArchiveStart(Bench):
    name = "repo-archive-start"
    summary = "RFD 0065 archive start versus depth-1 Git: readiness, bytes, GitHub bytes and archive age"
    units = "ms, bytes, s, count"
    owner = "repo archive (RFD 0065)"
    hosts = ("anywhere",)
    harness = HARNESS
    version = "1"
    floors = {"ready": 5.0, "archive_age": 1.0}

    def run(self, ctx: Context) -> None:
        repo = ctx.arg("repo")
        binary = ctx.arg("bin")
        if not repo or not binary:
            raise BenchError("repo-archive-start: pass --arg repo=PATH and --arg bin=PATH")
        out = ctx.workdir / "repo-archive-start.jsonl"
        cmd = [sys.executable, str(REPO_ROOT / HARNESS), "--repo", repo, "--bin", binary,
               "--runs", ctx.arg("runs", "3"), "--out", str(out)]
        for key in ("url", "branch", "store"):
            if ctx.arg(key):
                cmd += [f"--{key}", ctx.arg(key)]
        if ctx.dry_run:
            print("dry run:", shlex.join(cmd))
            raise BenchError("dry run")
        result = subprocess.run(cmd, cwd=REPO_ROOT, text=True, capture_output=True, timeout=7200, check=False)
        if result.returncode:
            raise BenchError(f"repo-archive-start: harness failed ({result.returncode}): {result.stderr.strip()[-500:]}")
        self.ingest(ctx, out)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            rows = [json.loads(line) for line in Path(path).read_text(encoding="utf-8").splitlines() if line.strip()]
        except (OSError, json.JSONDecodeError) as exc:
            raise BenchError(f"repo-archive-start: {path}: invalid JSONL: {exc}") from exc
        samples = [row for row in rows if row.get("kind") == "sample" and row.get("clean")]
        if not samples:
            raise BenchError(f"repo-archive-start: {path}: no clean samples")
        for arm in ("clone", "archive"):
            arm_rows = [row for row in samples if row.get("arm") == arm]
            if not arm_rows:
                ctx.notes.append(f"{arm}: no clean samples")
                continue
            labels = {"arm": arm}
            ctx.row("ready", unit="ms", samples=[row["ready_ms"] for row in arm_rows], labels=labels)
            ctx.row("source_bytes", unit="bytes", samples=[row["source_bytes"] for row in arm_rows], labels=labels)
            ctx.row("github_bytes", unit="bytes", samples=[row["github_bytes"] for row in arm_rows], labels=labels)
            if arm == "archive":
                ctx.row("archive_age", unit="s", samples=[row["archive_age_s"] for row in arm_rows], labels=labels)
        summary = next((row for row in rows if row.get("kind") == "summary"), None)
        if summary is None:
            raise BenchError(f"repo-archive-start: {path}: no summary")
        ctx.row("target_met", value=float(bool(summary.get("archive_target_met"))), unit="count", better="higher",
                labels={"arm": "archive"})


BENCH = RepoArchiveStart()
