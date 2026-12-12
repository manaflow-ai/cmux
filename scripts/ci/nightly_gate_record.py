#!/usr/bin/env python3
"""Count each advisory nightly publish gate's green real nightly-next runs: the record a gate needs before it blocks.

    python3 scripts/ci/nightly_gate_record.py [report] [--repo OWNER/REPO] [--runs 20] [--summary FILE] [--json]
    python3 scripts/ci/nightly_gate_record.py write [--repo OWNER/REPO] [--runs 20]

.github/nightly-publish-gates.json lists every step that can stop a cmux NEXT nightly from publishing. A new gate lands
advisory and blocks only once `green_runs` names min_green_runs (10) consecutive green real nightly-next runs of it
(tests/test_nightly_publish_gates.py refuses a blocking gate without them). Before this script nobody counted: the
record was whatever a hand wrote. This reads the newest completed nightly.yml runs on nightly-next, newest first, and
for each advisory gate counts its unbroken streak of green runs:

- a gate with `record: {"job": NAME}` is green when that job (its verdict job) concluded success;
- else it is green when its own step (job / step in the registry) concluded success;
- a run where it did not run (skipped, absent, the run cancelled before it) neither counts nor breaks the streak;
- any other conclusion (failure, timed out, a cannot-run verdict job that failed) ends the streak.

report prints each advisory gate's streak and whether it is ready to block (and writes the table to --summary, a job
summary). write puts each advisory gate's streak (run ids, newest first) into its `green_runs`, for the pull request
that turns it blocking. Turning a gate blocking stays a reviewed change: its mode, and its switch variable.
The hourly watchdog (.github/workflows/nightly-next-watchdog.yml) runs report. GitHub reads: one runs list, one jobs
list per run; nothing is written to GitHub.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable

ROOT = Path(__file__).resolve().parents[2]
REGISTRY = ROOT / ".github/nightly-publish-gates.json"
WORKFLOW = "nightly.yml"
NEUTRAL = {"skipped", "cancelled", "neutral", None, ""}

Gh = Callable[[str], Any]


def gh_json(path: str) -> Any:
    return json.loads(subprocess.run(["gh", "api", path], capture_output=True, text=True, check=True).stdout)


def outcome(gate: dict, jobs: list[dict]) -> str | None:
    """success, failure, or None when the gate did not run in this run."""
    record = gate.get("record") or {}
    if record.get("job"):
        found = [j for j in jobs if j.get("name") == record["job"]]
        conclusion = found[0].get("conclusion") if found else None
    else:
        job = next((j for j in jobs if j.get("name") == gate["job"]), None)
        step = next((s for s in (job or {}).get("steps") or [] if s.get("name") == gate["step"]), None)
        conclusion = (step or {}).get("conclusion")
    if conclusion in NEUTRAL:
        return None
    return "success" if conclusion == "success" else "failure"


def streaks(registry: dict, runs: list[dict], jobs_of: Callable[[int], list[dict]]) -> dict[str, dict]:
    """{gate id: {green_runs: [run ids, newest first], broken_by: run id or None}} for each advisory gate."""
    gates = [g for g in registry["gates"] if g.get("mode") == "advisory"]
    out = {g["id"]: {"green_runs": [], "broken_by": None} for g in gates}
    open_gates = {g["id"]: g for g in gates}
    for run in runs:
        if not open_gates:
            break
        jobs = jobs_of(run["id"])
        for gid, gate in list(open_gates.items()):
            result = outcome(gate, jobs)
            if result == "success":
                out[gid]["green_runs"].append(run["id"])
            elif result == "failure":
                out[gid]["broken_by"] = run["id"]
                del open_gates[gid]
    return out


def collect(repo: str, count: int, gh: Gh = gh_json) -> tuple[dict, dict[str, dict]]:
    registry = json.loads(REGISTRY.read_text(encoding="utf-8"))
    runs = gh(f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?branch=nightly-next&status=completed&per_page={count}")
    runs = sorted(runs["workflow_runs"], key=lambda r: r.get("created_at") or "", reverse=True)

    def jobs_of(run_id: int) -> list[dict]:
        return gh(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")["jobs"]

    return registry, streaks(registry, runs, jobs_of)


def early_switches(registry: dict, found: dict[str, dict], repo_vars: dict) -> list[str]:
    """Advisory gates whose switch variable is on before their record: the one way a gate blocks without 10 green
    runs (a repository variable needs no pull request). The watchdog says so on the incident, once per gate."""
    need = registry["min_green_runs"]
    out = []
    for gate in registry["gates"]:
        switch = (gate.get("switch") or "").removeprefix("vars.")
        value = str(repo_vars.get(switch) or "").strip().lower() if switch else ""
        if gate.get("mode") == "advisory" and value not in ("", "0", "false", "off") \
                and len(found.get(gate["id"], {}).get("green_runs", [])) < need:
            out.append(gate["id"])
    return out


def render(registry: dict, found: dict[str, dict], repo: str) -> str:
    need = registry["min_green_runs"]
    lines = [f"### Nightly publish gates: green real nightly-next runs (a gate blocks only after {need})", "",
             "| Gate | Green in a row | Ready to block | Streak broken by |", "| --- | --- | --- | --- |"]
    for gid, row in found.items():
        n = len(row["green_runs"])
        broke = row["broken_by"]
        link = f"[{broke}](https://github.com/{repo}/actions/runs/{broke})" if broke else "-"
        lines.append(f"| {gid} | {n} | {'yes' if n >= need else 'no'} | {link} |")
    return "\n".join(lines)


def write(registry: dict, found: dict[str, dict]) -> dict:
    for gate in registry["gates"]:
        if gate["id"] in found:
            gate["green_runs"] = found[gate["id"]]["green_runs"]
    REGISTRY.write_text(json.dumps(registry, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
    return registry


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("command", nargs="?", default="report", choices=["report", "write"])
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY") or "manaflow-ai/cmux")
    parser.add_argument("--runs", type=int, default=20)
    parser.add_argument("--summary", type=Path)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--notify", action="store_true",
                        help="say an early switch (REPO_VARS, the workflow's toJSON(vars)) on the nightly-next incident")
    args = parser.parse_args(argv)
    registry, found = collect(args.repo, args.runs)
    early = early_switches(registry, found, json.loads(os.environ.get("REPO_VARS") or "{}"))
    for gid in early:
        gate = next(g for g in registry["gates"] if g["id"] == gid)
        text = (f"nightly gate record: {gate['switch']} is on, so the {gid} gate ({gate['job']} / {gate['step']}) "
                f"blocks publishing with {len(found[gid]['green_runs'])} of {registry['min_green_runs']} green real "
                f"nightly-next runs on record. Turn the variable off, or turn the gate blocking in "
                f".github/nightly-publish-gates.json once its record holds (scripts/ci/nightly_gate_record.py write).")
        print(f"::warning title=nightly gate {gid}::{text}")
        if args.notify:
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            import nightly_status  # noqa: PLC0415  (beside this script)
            nightly_status.github_deliver(args.repo, f"gate-switch|{gid}", text)
    if args.command == "write":
        write(registry, found)
    text = json.dumps(found, indent=1) if args.json else render(registry, found, args.repo)
    print(text)
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as fh:
            fh.write(render(registry, found, args.repo) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
