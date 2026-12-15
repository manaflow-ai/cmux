#!/usr/bin/env python3
"""Judge an agent chat perf run (ChatScrollBench's bench.json): fail on layout shift, on a regression, on a budget.

    gate.py BENCH_JSON [--budgets FILE] [--baseline BENCH_JSON] [--json OUT]

BENCH_JSON is the app's `Documents/chat-bench.json` from `run.sh` (the acpmux stress profile: a long chat of
acpmux notices, other agents' long messages, giant answers and tool output; passes open, expand, keyboard,
idle, stream, giantstream).

Every metric in budgets.json has:
  - `max`: the budget. Over it fails, with no baseline needed. Layout shift, blank frames and drift budgets are
    near zero: a row the reader sees must never move by itself, on any runner.
  - `regress`: with --baseline, the run fails when the metric is worse than the baseline's by more than
    `pct` percent and `abs` units together (both must be exceeded: a 2 ms frame over a 1 ms one is noise).
    Times and hitch counts depend on the host's load, so their regression bar is loose and their budget
    is the hard line.

A run that measured nothing (a pass with no frames, an open that never opened, an expand pass that found
nothing to open) fails: no record is not a pass.

Exit 0 pass, 1 fail, 2 the run is unreadable.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(path: Path) -> list[dict]:
    data = json.loads(path.read_text())
    if not isinstance(data, list) or not data:
        raise ValueError(f"{path}: not a chat bench report")
    return data


def summary(records: list[dict]) -> dict:
    for record in reversed(records):
        if record.get("summary"):
            return record
    raise ValueError("no summary record (the bench did not finish)")


def start(records: list[dict]) -> dict:
    return next((r for r in records if r.get("start")), {})


def metric(records: list[dict], name: str):
    """`pass.key` from the summary, `start.key` from the start record, or `phases.pass.key.field` summed
    over a pass's phase lines (`phases.idle.frameCpu.over16`)."""
    group, _, key = name.partition(".")
    if group == "start":
        return start(records).get(key)
    if group == "phases":
        pass_name, _, rest = key.partition(".")
        field, _, sub = rest.partition(".")
        values = []
        for record in records:
            if record.get("pass") != pass_name or "frames" not in record:
                continue
            value = record.get(field)
            if sub:
                value = value.get(sub) if isinstance(value, dict) else None
            if isinstance(value, (int, float)):
                values.append(value)
        return max(values) if values else None
    value = summary(records).get(group, {})
    return value.get(key) if isinstance(value, dict) else None


def judge(records: list[dict], budgets: dict, baseline: list[dict] | None) -> tuple[bool, list[dict]]:
    rows = []
    ok = True
    top = summary(records)
    if not top.get("ok", False):
        rows.append({"metric": "run", "value": top.get("error", "failed"), "verdict": "FAIL", "why": "the bench did not finish"})
        ok = False
    for name, rule in budgets["metrics"].items():
        value = metric(records, name)
        row = {"metric": name, "value": value, "max": rule.get("max")}
        verdict, why = "pass", ""
        if value is None:
            if rule.get("required", True):
                verdict, why = "FAIL", "not measured"
        else:
            if rule.get("min") is not None and value < rule["min"]:
                verdict, why = "FAIL", f"under its floor {rule['min']}"
            if rule.get("max") is not None and value > rule["max"]:
                verdict, why = "FAIL", f"over its budget {rule['max']}"
            if baseline is not None and "regress" in rule:
                base = metric(baseline, name)
                row["baseline"] = base
                if isinstance(base, (int, float)):
                    pct, absolute = rule["regress"].get("pct", 0), rule["regress"].get("abs", 0)
                    if value > base * (1 + pct / 100) and value - base > absolute:
                        verdict = "FAIL"
                        why = (why + "; " if why else "") + f"regressed from {base} (bar +{pct}% and +{absolute})"
        row["verdict"], row["why"] = verdict, why
        ok = ok and verdict != "FAIL"
        rows.append(row)
    return ok, rows


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("bench")
    parser.add_argument("--budgets", default=str(HERE / "budgets.json"))
    parser.add_argument("--baseline")
    parser.add_argument("--json")
    args = parser.parse_args(argv)
    try:
        records = load(Path(args.bench))
        baseline = load(Path(args.baseline)) if args.baseline else None
        budgets = json.loads(Path(args.budgets).read_text())
        ok, rows = judge(records, budgets, baseline)
    except (OSError, ValueError, KeyError) as error:
        print(f"gate: {error}", file=sys.stderr)
        return 2
    width = max(len(r["metric"]) for r in rows)
    for row in rows:
        base = f"  (baseline {row['baseline']})" if "baseline" in row else ""
        print(f"{row['verdict']:4s}  {row['metric']:{width}s}  {row['value']!s:>10}  budget {row.get('max')!s:>8}{base}  {row['why']}")
    print("gate: PASS" if ok else "gate: FAIL")
    if args.json:
        Path(args.json).write_text(json.dumps({"ok": ok, "rows": rows}, indent=1))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
