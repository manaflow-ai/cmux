#!/usr/bin/env python3
"""Per-step success and time of the production Cloud journey, and the chat start rate, over the last hour and day.

Reads the step tables (summary.md) the journey job of .github/workflows/cloud-journey-prod.yml keeps in its
cloud-journey-prod-<agent>-<model> artifacts, one directory per run (ROOT/<run id>/<artifact name>/summary.md, the
layout `gh run download` writes), and prints a Markdown report plus, with --json, the numbers.

A chat start is create machine -> the agent replies. A run is a failed start when one of START_STEPS failed (the
machine, its link, the login, the agent, the send or the reply). A run where no machine was created because the
journey's own login or setup refused (the probe login's usage limit, "no machine was created") is a skip, counted and
named apart, never a pass. Steps after the reply (cold create, listing, delete, conformance) are per-step rows only.

Leo, 2026-11-29: "WE CANNOT AFFORD TO BE UNRELIABLE WHEN STARTING FUCKING WORK". Goal: >= 99% chat starts every hour.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import re
from pathlib import Path

ROW = re.compile(r"^\| (pass|fail|skip|\*\*FAIL\*\*) \| (.+?) \| (\d+) \| (.*) \|$")
# Step names as the journey writes them, the parenthesised part dropped ("sign in (agent test account)" -> "sign in").
START_STEPS = ("create machine", "running", "connect", "pass Claude login", "pass Codex login", "start agent",
               "send chat", "first text", "reply")
NO_MACHINE = "no machine was created"
TARGET = 0.99


def step_name(raw: str) -> str:
    return re.sub(r"\s*\(.*?\)", "", raw).strip()


def parse(text: str) -> dict:
    """One run's summary.md: whether it passed and its rows (result, step, ms, detail)."""
    lines = text.splitlines()
    rows = []
    for line in lines:
        m = ROW.match(line.strip())
        if m:
            result, step, ms, detail = m.groups()
            rows.append({"result": "fail" if result == "**FAIL**" else result, "step": step_name(step),
                         "ms": int(ms), "detail": detail})
    return {"passed": bool(lines) and lines[0].startswith("PASS"), "rows": rows}


def start_verdict(run: dict) -> tuple[str, str]:
    """('ok' | 'fail' | 'skip', the failed start step or skip reason)."""
    fails = [r for r in run["rows"] if r["result"] == "fail"]
    created = any(r["step"] == "create machine" and r["result"] in ("pass", "fail") for r in run["rows"])
    for r in fails:
        if r["step"] in START_STEPS:
            if not created and NO_MACHINE in r["detail"]:
                return "skip", f"{r['step']}: {r['detail'][:120]}"
            return "fail", r["step"]
    if not created:
        return "skip", "the journey never reached create machine"
    if not any(r["step"] == "reply" and r["result"] == "pass" for r in run["rows"]):
        # The reply never ran: the first failed row is what stopped it (run 46147212934: the stub file's exec, 502).
        return "fail", fails[0]["step"] if fails else "reply"
    return "ok", ""


def pct(values: list[int], p: float) -> int | None:
    """Nearest-rank percentile."""
    if not values:
        return None
    v = sorted(values)
    return v[max(0, min(len(v) - 1, -(-int(p * 100) * len(v) // 100) - 1))]


def stats(runs: list[dict]) -> dict:
    """runs: [{'run': id, 'row': artifact name, 'at': iso or None, ...parse()}] -> the report's numbers."""
    steps: dict = {}
    order: list = []
    starts = {"ok": 0, "fail": 0, "skip": 0}
    failed_at: dict = {}
    skips: list = []
    failures: list = []
    for run in runs:
        verdict, why = start_verdict(run)
        starts[verdict] += 1
        if verdict == "fail":
            failed_at[why] = failed_at.get(why, 0) + 1
            detail = next((r["detail"] for r in run["rows"] if r["result"] == "fail" and r["step"] == why), "")
            failures.append({"run": run["run"], "row": run["row"], "step": why, "detail": detail[:200]})
        elif verdict == "skip":
            skips.append({"run": run["run"], "row": run["row"], "reason": why})
        for r in run["rows"]:
            if r["result"] == "skip":
                continue
            if r["step"] not in steps:
                steps[r["step"]] = {"pass": 0, "fail": 0, "ms": []}
                order.append(r["step"])
            s = steps[r["step"]]
            s[r["result"]] += 1
            if r["result"] == "pass":
                s["ms"].append(r["ms"])
    judged = starts["ok"] + starts["fail"]
    return {
        "runs": len(runs),
        "start": {**starts, "judged": judged, "rate": round(starts["ok"] / judged, 4) if judged else None,
                  "failed_at": dict(sorted(failed_at.items(), key=lambda kv: -kv[1])), "skips": skips,
                  "failures": failures},
        "steps": [{"step": name, "pass": steps[name]["pass"], "fail": steps[name]["fail"],
                   "rate": round(steps[name]["pass"] / (steps[name]["pass"] + steps[name]["fail"]), 4),
                   "p50_ms": pct(steps[name]["ms"], 0.5), "p95_ms": pct(steps[name]["ms"], 0.95)}
                  for name in order],
    }


def load(root: Path, since: dt.datetime | None, meta: dict) -> list[dict]:
    """Every ROOT/<run>/<artifact>/summary.md whose run started at or after SINCE (META: run id -> created_at ISO)."""
    runs = []
    for f in sorted(root.glob("*/*/summary.md")):
        run_id, row = f.parent.parent.name, f.parent.name
        at = meta.get(run_id)
        if since is not None and at is not None and dt.datetime.fromisoformat(at.replace("Z", "+00:00")) < since:
            continue
        if since is not None and at is None:
            continue
        runs.append({"run": run_id, "row": row, "at": at, **parse(f.read_text(errors="replace"))})
    return runs


def fmt_ms(ms: int | None) -> str:
    return "-" if ms is None else f"{ms / 1000:.1f} s"


def report(title: str, s: dict, run_url: str) -> str:
    st = s["start"]
    rate = "no judged run" if st["rate"] is None else f"{100 * st['rate']:.1f}%"
    met = "" if st["rate"] is None else (" (meets 99%)" if st["rate"] >= TARGET else " (below 99%)")
    out = [f"### {title}: chat starts {rate}{met}", "",
           f"{st['ok']} of {st['judged']} judged runs went from create machine to a reply; "
           f"{st['skip']} skipped (no machine: the journey's own login or setup, not counted); {s['runs']} runs read."]
    if st["failed_at"]:
        out.append("Failed start steps: " + ", ".join(f"{k} {v}" for k, v in st["failed_at"].items()) + ".")
    for k in st["skips"]:
        out.append(f"- skip [{k['run']}]({run_url}/{k['run']}) {k['row']}: {k['reason']}")
    for k in st["failures"]:
        out.append(f"- fail [{k['run']}]({run_url}/{k['run']}) {k['row']} at {k['step']}: {k['detail']}")
    out += ["", "| step | pass | judged | success | p50 | p95 |", "|---|---:|---:|---:|---:|---:|"]
    for r in sorted(s["steps"], key=lambda r: (r["rate"], r["step"])):
        n = r["pass"] + r["fail"]
        out.append(f"| {r['step']} | {r['pass']} | {n} | {100 * r['rate']:.1f}% | {fmt_ms(r['p50_ms'])} | "
                   f"{fmt_ms(r['p95_ms'])} |")
    return "\n".join(out) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("root", type=Path, help="ROOT/<run id>/<artifact>/summary.md")
    ap.add_argument("--runs", type=Path, help="JSON {run id: created_at} (gh run list); without it no time window")
    ap.add_argument("--now", help="ISO time the windows end at (default: now)")
    ap.add_argument("--json", type=Path, help="write the numbers here")
    ap.add_argument("--run-url", default="https://github.com/manaflow-ai/cmux/actions/runs")
    a = ap.parse_args(argv)
    meta = json.loads(a.runs.read_text()) if a.runs else {}
    now = dt.datetime.fromisoformat(a.now.replace("Z", "+00:00")) if a.now else dt.datetime.now(dt.timezone.utc)
    windows = {"1h": now - dt.timedelta(hours=1), "24h": now - dt.timedelta(hours=24)} if meta else {"all": None}
    result = {"at": now.strftime("%Y-%m-%dT%H:%M:%SZ"), "target": TARGET}
    text = []
    for name, since in windows.items():
        s = stats(load(a.root, since, meta))
        result[name] = s
        text.append(report(f"Last {name}" if since else "All runs read", s, a.run_url))
    print("\n".join(text))
    if a.json:
        a.json.write_text(json.dumps(result, indent=1) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
