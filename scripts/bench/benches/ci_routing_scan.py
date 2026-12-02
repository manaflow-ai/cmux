"""Compare the wall time of concurrent CI routing guards."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

from benchlib.bench import REPO_ROOT, Bench, BenchError, Context


class CiRoutingScan(Bench):
    name = "ci-routing-scan"
    summary = "Wall time of concurrent CI routing guards"
    units = "s"
    owner = "CI routing"
    hosts = ("anywhere",)
    harness = "scripts/measure/ci-routing-scan.py"
    version = "1"

    def run(self, ctx: Context) -> None:
        command = [sys.executable, self.harness, ctx.arg("scan") or "fork", ctx.arg("copies") or "4"]
        if ctx.dry_run:
            print("dry run:", " ".join(command))
            raise BenchError("dry run")
        result = subprocess.run(command, cwd=REPO_ROOT, check=True, stdout=subprocess.PIPE, text=True, timeout=300)
        path = ctx.workdir / "ci-routing-scan.json"
        path.write_text(result.stdout, encoding="utf-8")
        self.ingest(ctx, path)

    def ingest(self, ctx: Context, path: Path) -> None:
        result = json.loads(path.read_text(encoding="utf-8"))
        ctx.row("wall", result["seconds"], "s", labels={"scan": result["scan"], "copies": str(result["copies"])})


BENCH = CiRoutingScan()
