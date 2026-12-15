#!/usr/bin/env python3
"""Check scripts/cmux-next/mainline-bench.json and run its suites by hand at this checkout.

    python3 scripts/cmux-next/mainline_bench_adapters/suites.py [--where linux] [--only a,b] [--summary FILE]

The post-merge workflow runs the suites through scripts/cmux-next/mainline-bench.py (cmux#84412); this is the
by-hand run that prints each suite's wall time and row count, and the checks the tests hold the config and rows to.

A suite whose `needs` path is missing is skipped (an older commit without that bench). Each suite runs
under its timeout_s; the summary (JSON, one entry per suite) gives its status, wall seconds and row count,
and the suite's rows stay in its `out` JSONL. Exit 1 when a suite that ran failed or wrote no row.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
CONFIG = ROOT / "scripts" / "cmux-next" / "mainline-bench.json"
ROW_KEYS = {"metric", "value", "p50", "p95", "n", "unit", "better"}
SUITE_KEYS = {"name", "cmd", "out", "timeout_s", "needs", "where"}


def load_config(path: Path = CONFIG) -> dict:
    return json.loads(path.read_text())


def config_errors(config: dict) -> list[str]:
    """What is wrong with a mainline-bench/v1 config (pure)."""
    errors = []
    if config.get("schema") != "mainline-bench/v1":
        errors.append("schema is not mainline-bench/v1")
    names = set()
    outs = set()
    for suite in config.get("suites", []):
        name = suite.get("name", "?")
        missing = SUITE_KEYS - suite.keys()
        if missing:
            errors.append(f"{name}: missing {sorted(missing)}")
        if name in names:
            errors.append(f"{name}: duplicate name")
        names.add(name)
        if suite.get("out") in outs:
            errors.append(f"{name}: out {suite.get('out')} shared with another suite")
        outs.add(suite.get("out"))
        if suite.get("where") not in ("linux", "mac"):
            errors.append(f"{name}: where must be linux or mac")
        if not str(suite.get("out", "")).endswith(".jsonl"):
            errors.append(f"{name}: out must be a .jsonl path")
        if suite.get("where") == "linux" and not 0 < suite.get("timeout_s", 0) <= 480:
            errors.append(f"{name}: a linux suite's timeout_s must be within the 8-minute budget")
    return errors


def row_errors(line: str) -> list[str]:
    """What is wrong with one JSONL row (pure)."""
    try:
        row = json.loads(line)
    except json.JSONDecodeError as exc:
        return [f"not JSON: {exc}"]
    errors = [f"missing {key}" for key in sorted(ROW_KEYS - row.keys())]
    if row.get("better") not in ("lower", "higher"):
        errors.append("better must be lower or higher")
    if not isinstance(row.get("n"), int) or row.get("n", 0) < 1:
        errors.append("n must be a positive integer")
    return errors


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--where", default="linux")
    ap.add_argument("--only", default="")
    ap.add_argument("--summary")
    args = ap.parse_args(argv)
    config = load_config()
    errors = config_errors(config)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 2
    only = {name for name in args.only.split(",") if name}
    summary = []
    failed = False
    for suite in config["suites"]:
        if suite["where"] != args.where or (only and suite["name"] not in only):
            continue
        entry = {"name": suite["name"]}
        if not (ROOT / suite["needs"]).exists():
            entry["status"] = f"skipped: no {suite['needs']}"
        else:
            out = ROOT / suite["out"]
            out.unlink(missing_ok=True)
            start = time.monotonic()
            try:
                code = subprocess.run(["bash", "-c", suite["cmd"]], cwd=ROOT, timeout=suite["timeout_s"]).returncode
            except subprocess.TimeoutExpired:
                code = "timeout"
            entry["wall_s"] = round(time.monotonic() - start, 1)
            lines = out.read_text().splitlines() if out.exists() else []
            bad = [e for line in lines for e in row_errors(line)]
            entry["rows"] = len(lines)
            entry["n"] = sorted({json.loads(line)["n"] for line in lines}) if lines and not bad else []
            entry["status"] = "ok" if code == 0 and lines and not bad else f"failed: exit {code}, {len(lines)} rows"
            if bad:
                entry["bad_rows"] = bad[:5]
            failed |= entry["status"] != "ok"
        summary.append(entry)
        print(f"mainline-bench suite {json.dumps(entry)}", file=sys.stderr)
    if args.summary:
        Path(args.summary).write_text(json.dumps(summary, indent=2) + "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
