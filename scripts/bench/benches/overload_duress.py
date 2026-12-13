"""Overload duress: chats cut by a capacity storm go on by themselves through a pool outage, a
daemon kill and a VM hibernate (RFD 0205, Building row "Duress").

The harness (`scripts/measure/overload-duress-bench.py`) runs a throwaway acpmux home per case on
this machine with the stand-in agent, and writes one JSON report; `--arg import=PATH` reads one.
"""
from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

from benchlib.bench import REPO_ROOT, Bench, BenchError, Context

HARNESS = "scripts/measure/overload-duress-bench.py"


class OverloadDuress(Bench):
    name = "overload-duress"
    summary = "Chats a capacity storm cut that resume by themselves after a pool outage, a daemon kill and a VM hibernate"
    units = "%, count, s"
    owner = "RFD 0205 model overload smoothing"
    hosts = ("anywhere",)
    harness = HARNESS
    version = "1"

    def run(self, ctx: Context) -> None:
        if ctx.arg("import"):
            self.ingest(ctx, Path(ctx.arg("import")))
            return
        report = ctx.workdir / "overload-duress.json"
        command = [sys.executable, str(REPO_ROOT / HARNESS), "--n", ctx.arg("n", "20"), "--json", str(report)]
        if ctx.arg("bin"):
            command += ["--bin", ctx.arg("bin")]
        if ctx.dry_run:
            print("dry run:", " ".join(command))
            raise BenchError("dry run")
        got = subprocess.run(command, cwd=REPO_ROOT, text=True, capture_output=True, timeout=3600, check=False)
        if not report.exists():
            detail = (got.stderr or got.stdout).strip()[-500:]
            raise BenchError(f"overload-duress: harness wrote no report ({got.returncode}): {detail}")
        self.ingest(ctx, report)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            report: Any = json.loads(Path(path).read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise BenchError(f"overload-duress: cannot read {path}: {error}") from error
        cases = report.get("cases") if isinstance(report, dict) else None
        if not cases:
            raise BenchError(f"overload-duress: {path} has no cases")
        if report.get("host"):
            ctx.host["name"] = str(report["host"])
        for case in cases:
            labels = {"case": str(case["case"]), "n": str(case["n"])}
            ctx.row("resumed_pct", float(case["resumed_pct"]), "%", better="higher", labels=labels)
            ctx.row("stranded", int(case["stranded"]), "count", labels=labels)
            if case.get("resume_max_s") is not None:
                ctx.row("resume_max", float(case["resume_max_s"]), "s", labels=labels)
        ctx.notes.append(f"overload-duress: {report.get('version')}, delays {report.get('delays_ms')} ms")


BENCH = OverloadDuress()
