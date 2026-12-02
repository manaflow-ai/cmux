"""Record the Cargo dependency reuse matrix from a Linux CI run."""

from __future__ import annotations

import json
from pathlib import Path
import shlex
import subprocess

from benchlib.bench import Bench, BenchError, Context

HARNESS = "scripts/measure/cargo-target-portability.py"
MARKER = "CARGO-TARGET-PORTABILITY "


class CargoTargetPortability(Bench):
    name = "cargo-target-portability"
    summary = "Build time and fresh Cargo dependency units after moving the checkout or Cargo home"
    units = "s, count"
    owner = "CI"
    hosts = ("fleet",)
    harness = HARNESS
    version = "1"

    def run(self, ctx: Context) -> None:
        cmd = ["cmux-ci", "test", "--setup", "rust", "--timeout", "300", "--", "python3", HARNESS]
        if ctx.dry_run:
            print("dry run:", shlex.join(cmd))
            raise BenchError("dry run")
        log = ctx.workdir / "cargo-target-portability.log"
        with log.open("w", encoding="utf-8") as output:
            result = subprocess.run(cmd, stdout=output, stderr=subprocess.STDOUT, check=False)
        if result.returncode:
            raise BenchError(f"Cargo portability run exited {result.returncode}. See {log}")
        ctx.host.update({"name": "linux-ci", "os": "Linux"})
        self.ingest(ctx, log)

    def ingest(self, ctx: Context, path: Path) -> None:
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            _, marker, data = line.partition(MARKER)
            if marker and data.startswith("["):
                for row in json.loads(data):
                    labels = {"case": row["case"]}
                    ctx.row("build", row["seconds"], "s", labels=labels)
                    ctx.row("fresh_dependency_units", row["fresh_dep_units"], "count", better="higher", labels=labels)
                    ctx.row("compiled_dependency_units", row["compiled_dep_units"], "count", labels=labels)
                return
        raise BenchError(f"{path}: no Cargo target portability result")


BENCH = CargoTargetPortability()
