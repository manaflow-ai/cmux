#!/usr/bin/env python3
"""Cloud start benchmark (https://github.com/manaflow-ai/cmux/issues/73990).

Times real Cloud chat starts end to end with the cmux CLI and its own `--timings` stages:

  new        a new machine at --size (default sm: the size a warm spare is kept at)
  new-other  a new machine at --other-size (default lg: a size that usually has no spare)
  warm       a second chat on a running machine
  resume     a chat on a machine paused a moment before

Each run calls
  cmux chat --on vm:new:NAME --size S --no-folder --no-focus --harness claude --effort low \
      --prompt 'say hi' --wait --timings --json
(warm and resume name the machine by its id). `new`, `warm` and `resume` share one machine per run, in
that order, so one machine serves all three; `new-other` makes its own. Every machine this script makes
has a name starting with `bench73990-<run id>`, is written to OUT/ledger.txt before the start, and is
deleted (with any machine the platform made under the same name) when the run ends, on Ctrl-C and on
SIGTERM. `--cleanup OUT` deletes what an earlier, killed run left.

Output: OUT/raw/<case>-<n>.json (the CLI's answer, stderr and the script's own clock), OUT/results.json,
and OUT/table.md (median and max per case and step, in ms from Enter).

Run with: python3 -I scripts/cloud_start_bench.py --out /tmp/73990-bench/before
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import statistics
import subprocess
import sys
import time
from pathlib import Path

CASES = ("new", "new-other", "warm", "resume")
PROMPT = "say hi"
# The CLI's top-level stages, in order (ms from Enter).
TOP = ("created", "daemon_up", "connect", "session_start", "session_ready", "send", "sent", "reply")
# `cloud start-session`'s own steps (ms each) and the guest's start parts (ms each).
INNER = ("preflight", "connect.link", "approvals.status", "approvals.key", "copy", "anchor", "start")
GUEST = ("agent_home", "acpmux_connect", "checks", "session_new", "session_new_warm", "bind", "total")


class Bench:
    def __init__(self, args: argparse.Namespace) -> None:
        self.cli = args.cli
        self.out = Path(args.out)
        self.raw = self.out / "raw"
        self.raw.mkdir(parents=True, exist_ok=True)
        self.ledger = self.out / "ledger.txt"
        self.run_id = args.run_id or time.strftime("%m%d%H%M%S")
        self.args = args
        self.results: list[dict] = []
        self.made: set[str] = set()

    # -- CLI -----------------------------------------------------------------------------------------
    def cmux(self, *argv: str, timeout: float = 600) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        return subprocess.run(
            [self.cli, *argv], capture_output=True, text=True, timeout=timeout, env=env
        )

    def machines(self) -> list[dict]:
        try:
            ran = self.cmux("vm", "ls", "--json", timeout=240)
        except subprocess.TimeoutExpired:
            return []
        try:
            return json.loads(ran.stdout)["result"]["machines"]
        except (ValueError, KeyError, TypeError):
            return []

    def mine(self, names: set[str]) -> list[dict]:
        return [m for m in self.machines() if (m.get("title") or "") in names]

    # -- ledger and cleanup --------------------------------------------------------------------------
    def remember(self, name: str) -> None:
        assert name.startswith("bench73990-"), name
        self.made.add(name)
        with self.ledger.open("a") as f:
            f.write(name + "\n")

    def delete(self, names: set[str]) -> list[str]:
        """Deletes through the app (`kill-machine`), then reads the list until the machines are gone.
        A machine whose delete is already running answers "does not permit this lifecycle intent"."""
        gone: list[str] = []
        asked: set[str] = set()
        deadline = time.time() + 300
        while time.time() < deadline:
            left = self.mine(names)
            if not left:
                return gone
            for m in left:
                mid = m["machine_id"]
                if mid in asked:
                    continue
                try:
                    ran = self.cmux("vm", "kill-machine", "--target", f"vm:{mid}", "--yes", "--json",
                                    timeout=120)
                    text = (ran.stdout + ran.stderr).strip()
                    if ran.returncode == 0 or "does not permit" in text:
                        asked.add(mid)
                        gone.append(f'{mid} {m.get("title")}')
                    else:
                        print(f"delete {mid}: {text[:200]}", file=sys.stderr)
                except subprocess.TimeoutExpired:
                    print(f"delete {mid}: the app did not answer in 120 s", file=sys.stderr)
            time.sleep(5)
        return gone

    def cleanup(self) -> None:
        names = set(self.made)
        if self.ledger.exists():
            names |= {l.strip() for l in self.ledger.read_text().splitlines() if l.strip()}
        names = {n for n in names if n.startswith("bench73990-")}
        if not names:
            return
        gone = self.delete(names)
        for g in gone:
            print(f"deleted {g}", file=sys.stderr)
        left = self.mine(names)
        if left:
            print(f"STILL THERE: {[m['machine_id'] for m in left]}", file=sys.stderr)

    # -- one timed start -----------------------------------------------------------------------------
    def chat(self, case: str, n: int, target: str, size: str | None) -> dict:
        argv = ["chat", "--on", target]
        if size:
            argv += ["--size", size]
        argv += ["--no-folder", "--no-focus", "--harness", "claude", "--effort", "low",
                 "--prompt", PROMPT, "--wait", "--timings", "--json", "--timeout", "300"]
        t0 = time.time()
        try:
            ran = self.cmux(*argv, timeout=480)
            code, stdout, stderr = ran.returncode, ran.stdout, ran.stderr
        except subprocess.TimeoutExpired as e:
            code, stdout, stderr = -1, e.stdout or "", (e.stderr or "") + "\n[bench: killed at 480 s]"
            if isinstance(stdout, bytes):
                stdout = stdout.decode(errors="replace")
            if isinstance(stderr, bytes):
                stderr = stderr.decode(errors="replace")
        wall = round((time.time() - t0) * 1000)
        try:
            answer = json.loads(stdout)
        except ValueError:
            answer = {}
        row = summarize(case, n, t0, wall, code, answer, stderr)
        # This Mac's app runs every CLI step, so a loaded Mac slows a start: compare runs at like load.
        row["load1"] = round(os.getloadavg()[0], 1)
        (self.raw / f"{case}-{n}.json").write_text(json.dumps(
            {"case": case, "n": n, "argv": argv, "t0_ms": round(t0 * 1000), "wall_ms": wall,
             "exit": code, "answer": answer, "stderr": stderr, "row": row}, indent=1))
        self.results.append(row)
        print(f"{case}#{n}: exit {code}, wall {wall} ms, reply {row.get('reply')} ms, "
              f"after turn end {row.get('reply_after_turn')} ms", file=sys.stderr, flush=True)
        return row

    def wait_status(self, machine_id: str, want: str, limit: float = 180) -> int:
        start = time.time()
        while time.time() - start < limit:
            for m in self.machines():
                if m.get("machine_id") == machine_id and m.get("status") == want:
                    return round((time.time() - start) * 1000)
            time.sleep(2)
        return -1

    # -- cases ---------------------------------------------------------------------------------------
    def lifecycle(self, n: int, cases: list[str]) -> None:
        """new, then warm, then resume, on one machine."""
        name = f"bench73990-{self.run_id}-m{n}"
        self.remember(name)
        try:
            row = self.chat("new" if "new" in cases else "setup", n, f"vm:new:{name}", self.args.size)
            machine = row.get("machine_id")
            if not machine:
                return
            if "warm" in cases:
                time.sleep(self.args.settle)
                self.chat("warm", n, f"vm:{machine}", None)
            if "resume" in cases:
                ran = self.cmux("vm", "pause-machine", "--target", f"vm:{machine}", "--json", timeout=180)
                if ran.returncode != 0:
                    print(f"pause {machine}: {ran.stderr.strip()[:300]}", file=sys.stderr)
                    return
                paused = self.wait_status(machine, "paused")
                print(f"paused {machine} in {paused} ms", file=sys.stderr)
                time.sleep(self.args.paused_for)
                self.chat("resume", n, f"vm:{machine}", None)
        finally:
            if not self.args.keep:
                self.delete({name})

    def other(self, n: int) -> None:
        name = f"bench73990-{self.run_id}-o{n}"
        self.remember(name)
        try:
            self.chat("new-other", n, f"vm:new:{name}", self.args.other_size)
        finally:
            if not self.args.keep:
                self.delete({name})

    def run(self) -> None:
        cases = self.args.cases
        for n in range(1, self.args.runs + 1):
            if {"new", "warm", "resume"} & set(cases):
                self.lifecycle(n, cases)
            if "new-other" in cases and n <= self.args.other_runs:
                self.other(n)
            self.write()

    def write(self) -> None:
        (self.out / "results.json").write_text(json.dumps(self.results, indent=1))
        (self.out / "table.md").write_text(table(self.results, self.args))


def summarize(case: str, n: int, t0: float, wall: int, code: int, a: dict, stderr: str) -> dict:
    row: dict = {"case": case, "n": n, "exit": code, "wall": wall,
                 "machine_id": a.get("machine_id"), "new_machine": a.get("new_machine")}
    stages = a.get("stages") or {}
    for k in TOP:
        if isinstance(stages.get(k), (int, float)):
            row[k] = stages[k]
    steps = ((a.get("stages_ms") or {}).get("steps")) or []
    execs = []
    for s in steps:
        name = s.get("step")
        if name == "cloud start-session":
            row["start_session"] = s.get("ms")
            detail = s.get("detail") or {}
            for inner in detail.get("steps") or []:
                if inner.get("step") in INNER:
                    row["ss." + inner["step"]] = inner.get("ms")
            for k, v in (detail.get("machine") or {}).items():
                if k in GUEST:
                    row["guest." + k] = v
        elif name == "cloud new-machine":
            row["new_machine_ms"] = s.get("ms")
        elif name in ("link send", "link observe"):
            row[name.replace(" ", "_")] = f'{s.get("ms")}ms code {s.get("code")}'
        elif name == "cloud exec":
            execs.append(s.get("ms"))
    row["execs"] = execs
    link = a.get("link") or {}
    row["link"] = (f'{link.get("attempts")} dial(s), wait {link.get("machine_wait_ms")} ms, '
                   f'link {link.get("link_ms")} ms') if link else None
    row["wait_route"] = a.get("wait_route")
    row["settings_route"] = a.get("settings_route")
    turn = a.get("turn") or {}
    agent = turn.get("agentStart") or {}
    row["agent_ready"] = agent.get("readyMs")
    row["first_prompt"] = agent.get("firstPromptMs")
    row["system_init"] = turn.get("systemInitMs")
    row["turn_wall"] = turn.get("wallMs")
    if isinstance(turn.get("endedAt"), (int, float)):
        row["turn_end"] = round(turn["endedAt"] - t0 * 1000)
        if isinstance(row.get("reply"), (int, float)):
            row["reply_after_turn"] = row["reply"] - row["turn_end"]
    if code != 0:
        err = a.get("error") or {}
        row["error"] = (err.get("code") or "") + " " + (err.get("message") or stderr.strip()[-300:])
    return row


COLUMNS = (
    ("wall", "wall (process)"), ("created", "machine"), ("daemon_up", "daemon up"),
    ("connect", "connect"), ("session_ready", "session ready"), ("sent", "prompt sent"),
    ("turn_end", "turn done"), ("reply", "reply"), ("reply_after_turn", "reply − turn done"),
)
STEP_COLUMNS = (
    ("new_machine_ms", "new-machine"), ("start_session", "start-session"),
    ("ss.preflight", "preflight"), ("ss.connect.link", "connect.link"),
    ("ss.approvals.status", "approvals.status"), ("ss.approvals.key", "approvals.key"),
    ("ss.copy", "copy"), ("ss.anchor", "anchor"), ("ss.start", "guest start"),
    ("guest.agent_home", "of it: home pull"), ("first_prompt", "agent first prompt"),
)


def stat(rows: list[dict], key: str) -> str:
    vals = [r[key] for r in rows if isinstance(r.get(key), (int, float))]
    if not vals:
        return "–"
    med = statistics.median(vals)
    return f"{med:,.0f} / {max(vals):,.0f}".replace(",", " ")


def table(results: list[dict], args: argparse.Namespace) -> str:
    cases = [c for c in ("new", "setup", "new-other", "resume", "warm") if any(r["case"] == c for r in results)]
    by = {c: [r for r in results if r["case"] == c] for c in cases}
    out = [f"Cloud start bench, {time.strftime('%Y-%m-%d %H:%M %Z')}, CLI `{args.cli}`, "
           f"new at `{args.size}`, new-other at `{args.other_size}`. Cells: median / max ms (runs).", ""]
    for title, cols in (("From Enter (ms)", COLUMNS), ("Steps (ms each)", STEP_COLUMNS)):
        out.append(f"**{title}**")
        out.append("")
        out.append("| case | runs | " + " | ".join(h for _, h in cols) + " |")
        out.append("|---|---:|" + "---:|" * len(cols))
        for c in cases:
            rows = by[c]
            ok = sum(1 for r in rows if r["exit"] == 0)
            out.append(f"| {c} | {ok}/{len(rows)} | " + " | ".join(stat(rows, k) for k, _ in cols) + " |")
        out.append("")
    out.append("**Per run: routes and failures**")
    out.append("")
    for r in results:
        out.append(f"- {r['case']}#{r['n']} exit {r['exit']} (load {r.get('load1')}): wait {r.get('wait_route')}, "
                   f"settings {r.get('settings_route')}, link send {r.get('link_send')}, "
                   f"execs {r.get('execs')}, link {r.get('link')}"
                   + (f", error {r['error']}" if r.get("error") else ""))
    return "\n".join(out) + "\n"


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--cli", default=shutil.which("cmux") or "cmux")
    p.add_argument("--cases", default="new,new-other,warm,resume",
                   help="comma list of " + ", ".join(CASES))
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--other-runs", type=int, default=2, help="runs of new-other (it costs a cold create)")
    p.add_argument("--size", default="sm")
    p.add_argument("--other-size", default="lg")
    p.add_argument("--settle", type=float, default=5, help="seconds between new and warm")
    p.add_argument("--paused-for", type=float, default=20, help="seconds a machine stays paused")
    p.add_argument("--out", required=True)
    p.add_argument("--run-id")
    p.add_argument("--keep", action="store_true", help="do not delete machines (debug)")
    p.add_argument("--cleanup", action="store_true", help="only delete what OUT/ledger.txt lists")
    args = p.parse_args()
    args.cases = [c.strip() for c in args.cases.split(",") if c.strip()]
    bad = [c for c in args.cases if c not in CASES]
    if bad:
        p.error(f"unknown case(s): {bad}")
    bench = Bench(args)

    def stop(signum, _frame):
        print(f"signal {signum}: deleting this run's machines", file=sys.stderr)
        bench.cleanup()
        sys.exit(130)

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    if args.cleanup:
        bench.cleanup()
        return 0
    try:
        bench.run()
    finally:
        bench.write()
        if not args.keep:
            bench.cleanup()
    print((bench.out / "table.md").read_text())
    return 0


if __name__ == "__main__":
    sys.exit(main())
