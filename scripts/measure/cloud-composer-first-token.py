#!/usr/bin/env python3
"""Cloud composer start, Send to first token, the way a person starts one (cmux composer, Cloud + a folder picked).

Austin, 2026-12-04: "get the cloud startup time down to 2s and the claude starting to take 3s so time to first
token is 5s ... figure out how we can do this via the gui as well ... composer chat". The budget this checks, per run,
from the Send (the app's own `cloud send to first token:` line, CloudSendTimeline.swift):

  machine ready   the start's machine step ended (plan, connect, route)          <= --machine-ms (2000)
  Claude ready    machine ready to the agent's first token                        <= --agent-ms   (3000)
  first token     Send to the agent's first token                                 <= --total-ms   (5000)

Each run drives a running DEBUG (or CMUX_BENCH_HOOKS) build signed in to Cloud through its own CLI and control socket,
with the composer's own verbs (`debug.agent_pane`: the actions a click or key runs, no focus taken): a new agent chat on
this Mac, the folder picked (`pick_folder`, then the trust prompt's Trust), Cloud picked (`run_mode cloud`), `--think`
seconds as a person types (the compose's reserve and prep run meanwhile, CloudComposePrepLedger.swift), then Return
(`compose_send`). The app's log line is read from the unified log as it is written (`log stream`, info level, the app's
pid), so nothing in the app changes for the bench.

  python3 -I scripts/measure/cloud-composer-first-token.py \
      --cli "<app>/Contents/Resources/bin/cmux" --socket /tmp/cmux-debug-<tag>.sock --runs 5 --out /tmp/ccft

Every machine a run's start made is deleted at the end (listed before and after the run; only new rows whose name the
start gave, never a machine that was there before). Output: OUT/runs.jsonl (one row per run) and OUT/summary.md
(median and max per stage, and PASS when every run met every budget). Exit 0 on PASS, 1 when a run missed a budget or
failed, 3 when the rig could not run. Never run in CI: each run chats with a real model.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

LINE = "cloud send to first token: "
MACHINE_STEPS = ("preflight", "machine.plan", "machine.connect", "machine.route", "machine")


def parse_line(text: str) -> dict | None:
    """`cloud send to first token: TOTAL ms; STEP MS, ...; machine PHASE MS, ...; verdict` -> fields."""
    at = text.find(LINE)
    if at < 0:
        return None
    parts = [part.strip() for part in text[at + len(LINE):].split(";")]
    total = re.match(r"(\d+) ms", parts[0] or "")
    if not total:
        return None
    steps: list[tuple[str, int]] = []
    for item in (parts[1] if len(parts) > 1 else "").split(","):
        found = re.match(r"\s*(.+?)\s+(\d+)\s*$", item)
        if found:
            steps.append((found.group(1), int(found.group(2))))
    phases = {}
    for part in parts[2:]:
        if part.startswith("machine "):
            for item in part[len("machine "):].split(","):
                found = re.match(r"\s*(\S+)\s+(\d+)\s*$", item)
                if found:
                    phases[found.group(1)] = int(found.group(2))
    # Steps run back to back from the Send: a step's end is the sum of the steps up to it.
    ends, at_ms = {}, 0
    for name, ms in steps:
        at_ms += ms
        ends[name] = at_ms
    machine_ready = max((ends[name] for name in MACHINE_STEPS if name in ends), default=None)
    return {"total_ms": int(total.group(1)), "steps": steps, "ends": ends, "machine_phases": phases,
            "machine_ready_ms": machine_ready,
            "agent_ms": None if machine_ready is None else int(total.group(1)) - machine_ready}


class App:
    def __init__(self, cli: str, socket_path: str):
        self.cli, self.socket = cli, socket_path
        # The build's own app, never the caller's (as chat-move-nightly-readback.py's cli_of): its control socket as
        # CMUX_SOCKET_PATH and its bundle id, with no acpmux or sign-in names of the shell that runs the bench.
        self.env = {k: v for k, v in os.environ.items()
                    if k not in ("CMUX_BUNDLE_ID", "CMUX_TAG", "CMUX_SOCKET_PATH", "CMUX_TUI_SOCKET", "CMUX_CHIEF_HOME",
                                 "ACPMUX_HOME", "ACPMUX_SOCKET", "ACPMUX_SESSION_ID", "CMUX_CI_SIGNIN_FILE")}
        self.env["CMUX_SOCKET_PATH"] = socket_path
        plist = Path(cli).resolve().parents[2] / "Info.plist"
        if plist.is_file():
            import plistlib
            with open(plist, "rb") as handle:
                self.env["CMUX_BUNDLE_ID"] = plistlib.load(handle).get("CFBundleIdentifier", "")

    def run(self, *argv: str, timeout: float = 120) -> tuple[int, str, str]:
        try:
            done = subprocess.run([self.cli, *argv], capture_output=True, text=True,
                                  timeout=timeout, env=self.env)
            return done.returncode, done.stdout, done.stderr
        except subprocess.TimeoutExpired:
            return 124, "", f"timed out after {timeout} s"

    def call(self, method: str, params: dict | None = None, timeout: float = 90) -> dict:
        code, out, err = self.run("app", "call", method, json.dumps(params or {}), "--json", timeout=timeout)
        try:
            value = json.loads(out) if out.strip() else {}
        except ValueError:
            value = {}
        if code != 0:
            return {"error": (value.get("error") or {}).get("message") if isinstance(value.get("error"), dict)
                    else (err or out).strip()[:300]}
        return value.get("result", value) if isinstance(value, dict) else {}

    def pane(self, action: str, pane: str | None = None, timeout: float = 90, **params) -> dict:
        body = {"action": action, **params}
        if pane:
            body["pane"] = pane
        return self.call("debug.agent_pane", body, timeout=timeout)

    def machines(self) -> dict[str, dict]:
        code, out, _ = self.run("cloud", "list-machines", "--json", timeout=90)
        try:
            rows = json.loads(out).get("machines") or [] if code == 0 else []
        except ValueError:
            rows = []
        return {row["machine_id"]: row for row in rows if isinstance(row, dict) and row.get("machine_id")}

    def pid(self) -> int | None:
        code, out, _ = self.run("app", "identify", "--json", timeout=60)
        try:
            found = json.loads(out) if code == 0 else {}
        except ValueError:
            found = {}
        found = found.get("result", found) if isinstance(found, dict) else {}
        return found.get("pid") if isinstance(found.get("pid"), int) else None


class LogTail:
    """`log stream` of the app's info lines with the timeline's prefix (and the compose prep's), from now on."""

    def __init__(self, pid: int | None):
        predicate = 'subsystem == "com.cmuxterm.app.next" AND (eventMessage CONTAINS "cloud send to first token" ' \
                    'OR eventMessage CONTAINS "cloud compose prep" OR eventMessage CONTAINS "cloud start prewarm")'
        argv = ["log", "stream", "--level", "info", "--style", "ndjson", "--predicate", predicate]
        if pid:
            argv += ["--process", str(pid)]
        self.proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.lines: list[tuple[float, str]] = []
        self.lock = threading.Lock()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        for raw in self.proc.stdout or []:
            try:
                message = json.loads(raw).get("eventMessage", "")
            except ValueError:
                continue
            with self.lock:
                self.lines.append((time.monotonic(), message))

    def since(self, t0: float) -> list[str]:
        with self.lock:
            return [message for at, message in self.lines if at >= t0]

    def stop(self) -> None:
        self.proc.terminate()


def fixture(root: Path) -> Path:
    """A small git project, as a person's folder: a README and a few source files, one commit."""
    folder = root / f"ccft-{secrets.token_hex(3)}"
    (folder / "src").mkdir(parents=True)
    (folder / "README.md").write_text("# first token bench\n")
    for i in range(20):
        (folder / "src" / f"m{i}.py").write_text(f"def f{i}():\n    return {i}\n")
    subprocess.run(["git", "-C", str(folder), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(folder), "add", "-A"], check=True)
    subprocess.run(["git", "-C", str(folder), "-c", "user.name=bench", "-c", "user.email=bench@example.invalid",
                    "commit", "-qm", "init"], check=True)
    return folder


def one_run(app: App, tail: LogTail, folder: Path, think: float, timeout: float, n: int) -> dict:
    row: dict = {"run": n, "think_s": think}
    opened = app.call("action.run", {"action": "palette.newAgentChat", "args": {"host": "local"}, "wait": True})
    answered = opened.get("result") if isinstance(opened.get("result"), dict) else opened
    pane = answered.get("pane") if isinstance(answered, dict) else None
    for _ in range(30):
        state = app.pane("chat_state", pane)
        if state.get("pane") and not state.get("error"):
            pane = state["pane"]
            break
        time.sleep(1)
    if not pane:
        row["error"] = f"no new chat pane: {json.dumps(opened)[:200]}"
        return row
    picked = app.pane("pick_folder", pane, cwd=str(folder))
    if picked.get("error"):
        row["error"] = f"folder pick: {picked['error']}"
        return row
    app.pane("click", pane, text="Trust")
    t_pick = time.monotonic()
    run_mode = app.pane("run_mode", pane, mode="cloud")
    if run_mode.get("runMode") != "cloud":
        row["error"] = f"Cloud pick: {run_mode.get('error') or run_mode.get('runMode')}"
        return row
    time.sleep(max(0.0, think - (time.monotonic() - t_pick)))
    word = f"ccft{secrets.token_hex(3)}"
    t_send = time.monotonic()
    sent = app.pane("compose_send", pane, text=f"Reply with exactly the word {word} and nothing else.", timeout=60)
    if sent.get("error") or sent.get("sent") is not True:
        # The composer kept the draft (signed out, "Connect Claude to use Cloud", no machine): nothing starts, so no
        # wait for a first token that never comes. The composer as drawn says why.
        composer = app.pane("chat_state", pane).get("composer")
        row["error"] = f"compose_send: {sent.get('error') or sent}; composer {json.dumps(composer)[:300]}"
        return row
    deadline = t_send + timeout
    parsed = None
    while time.monotonic() < deadline and parsed is None:
        for message in tail.since(t_send):
            parsed = parse_line(message)
            if parsed:
                break
        time.sleep(0.25)
    row["log"] = [m for m in tail.since(t_pick) if LINE not in m][-12:]
    if not parsed:
        row["error"] = f"no first-token line in {timeout:.0f} s"
        return row
    row.update(parsed)
    return row


def summarize(rows: list[dict], budgets: dict[str, int]) -> tuple[str, bool]:
    ok_rows = [r for r in rows if "error" not in r]
    lines = [f"Cloud composer first token, {time.strftime('%Y-%m-%d %H:%M %Z')}: {len(ok_rows)}/{len(rows)} runs timed.", "",
             "| stage | budget | median | max | met |", "|---|---:|---:|---:|---|"]
    passed = len(ok_rows) == len(rows) and bool(rows)
    for key, label in (("machine_ready_ms", "machine ready"), ("agent_ms", "Claude ready (to first token)"),
                       ("total_ms", "first token")):
        values = [r[key] for r in ok_rows if isinstance(r.get(key), int)]
        if not values:
            lines.append(f"| {label} | {budgets[key]} | - | - | no |")
            passed = False
            continue
        met = max(values) <= budgets[key]
        passed &= met
        lines.append(f"| {label} | {budgets[key]} | {int(statistics.median(values))} | {max(values)} | {'yes' if met else 'no'} |")
    lines += ["", "Per run (steps from the Send, ms each):", ""]
    for r in rows:
        if "error" in r:
            lines.append(f"- run {r['run']}: FAILED: {r['error']}")
        else:
            steps = ", ".join(f"{name} {ms}" for name, ms in r["steps"])
            lines.append(f"- run {r['run']}: total {r['total_ms']} (machine {r['machine_ready_ms']}, agent {r['agent_ms']}): {steps}")
    lines += ["", "PASS" if passed else "FAIL"]
    return "\n".join(lines), passed


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--cli", required=True, help="the build's own bundled cmux")
    parser.add_argument("--socket", required=True, help="the build's control socket (/tmp/cmux-debug-<tag>.sock)")
    parser.add_argument("--folder", help="the folder each run starts in (default: a small git project made here)")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--think", type=float, default=10.0, help="seconds from the Cloud pick to Return (typing)")
    parser.add_argument("--timeout", type=float, default=180.0)
    parser.add_argument("--machine-ms", type=int, default=2000)
    parser.add_argument("--agent-ms", type=int, default=3000)
    parser.add_argument("--total-ms", type=int, default=5000)
    parser.add_argument("--keep-machines", action="store_true")
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    app = App(args.cli, args.socket)
    if app.call("debug.agent_pane", {"action": "chat_state"}).get("error", "").startswith("method"):
        print("CCFT rig: the app answers no debug.agent_pane (a Release build); use a DEBUG or bench-hooks build")
        return 3
    work = Path(tempfile.mkdtemp(prefix="ccft-"))
    folder = Path(args.folder) if args.folder else fixture(work)
    before = set(app.machines())
    tail = LogTail(app.pid())
    rows: list[dict] = []
    stop = {"now": False}
    signal.signal(signal.SIGTERM, lambda *_: stop.update(now=True))
    try:
        for n in range(1, args.runs + 1):
            if stop["now"]:
                break
            row = one_run(app, tail, folder, args.think, args.timeout, n)
            row["load1"] = round(os.getloadavg()[0], 1)
            rows.append(row)
            with (out / "runs.jsonl").open("a") as f:
                f.write(json.dumps(row) + "\n")
            shown = row.get("error") or f"total {row['total_ms']} ms (machine {row['machine_ready_ms']}, agent {row['agent_ms']})"
            print(f"CCFT run {n}: {shown}", flush=True)
            time.sleep(3)
    finally:
        tail.stop()
        if not args.keep_machines:
            made = sorted(set(app.machines()) - before)
            for machine in made:
                app.run("vm", "kill-machine", "--target", f"vm:{machine}", "--yes", "--json", timeout=120)
            if made:
                print(f"CCFT deleted {len(made)} machine(s) this run made", flush=True)
        if not args.folder:
            shutil.rmtree(work, ignore_errors=True)
    text, passed = summarize(rows, {"machine_ready_ms": args.machine_ms, "agent_ms": args.agent_ms, "total_ms": args.total_ms})
    (out / "summary.md").write_text(text + "\n")
    print(text)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
