#!/usr/bin/env python3
"""Cloud move latency: Move to Cloud and Bring Back Local, start to the first reply at the new place, by phase.

Leo, 2026-12-02: "what else do we need for moving to cloud and back to work?"

cloud-move-latency.sh makes a side copy of a NIGHTLY (or of a dev build of a commit), signs it in with the step's
agent session and launches it; this drives the copy's own bundled `cmux`:

  1 one chat here (`cmux chat --on here --cwd FOLDER --wait`) in a small git folder, and one warm turn
  2 RUNS times: L->C, then C->L. Each move is
       `cmux move SESSION --to cloud|MACHINE --timings --json` (the app's Move to Cloud; `--to here` is its Bring Back
       Local: the CLI returns once the app shows the chat where it went), then at once the chat's next prompt there
       (`cmux chat send SESSION --on vm:M|here --wait --json`), whose answer carries `turn_ms.first_output`.
     total_ms = the move's start to the first reply at the new place = (move start -> send start) + first_output.
     The app's own step times (preflight, machine, sync, freeze, carry, commit, attach, release, with each step's
     `cmux link agent move` phases) are read from `cloud.place.get {session}` on the copy's control socket (the Rust
     move reducer's kept view, moves/place.rs).
  3 result.json (every run), runs/NN-<dir>.json, and summary.md + summary.json: p50/p95 per direction of total_ms and
     of each phase, against RFD 0058's budget (p95 10 s).

Phases of a row: preflight machine sync freeze carry commit attach release (the app's steps), cli_tail (the move
command's wall time less the steps: the CLI's routing and its wait for the app's topology), send_gap (CLI spawn to
the turn's start, send wall less first output's own clock is not split: it is in first_reply), first_reply
(turn_ms.first_output: the agent's start at the new place to its first output).

Prints CML lines; exit 0 when every run measured, 1 when a move or turn failed (still summarized), 3 for the rig.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import plistlib
import socket
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmv", HERE / "chat-move-nightly-readback.py")
cmv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmv)

STEPS = ["preflight", "machine", "sync", "freeze", "carry", "commit", "attach", "release"]
PHASES = STEPS + ["cli_tail", "send_gap", "first_reply"]
BUDGET_MS = 10_000
SEND_S = 300
MOVE_S = 1500
PROMPT = "Reply with exactly: ok"


def pct(values: list, q: float):
    """Nearest-rank percentile (p50 of 10 is the 5th, p95 of 10 the 10th)."""
    xs = sorted(v for v in values if isinstance(v, (int, float)))
    if not xs:
        return None
    return xs[max(0, math.ceil(q / 100 * len(xs)) - 1)]


def socket_call(path: str, method: str, params: dict, timeout: float = 15) -> dict | None:
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(path)
            sock.sendall((json.dumps({"id": 1, "method": method, "params": params}) + "\n").encode())
            buf = b""
            while b"\n" not in buf:
                chunk = sock.recv(1 << 20)
                if not chunk:
                    break
                buf += chunk
        reply = json.loads(buf.split(b"\n", 1)[0])
    except (OSError, ValueError):
        return None
    if not isinstance(reply, dict) or reply.get("error") or reply.get("ok") is False:
        return None
    return reply.get("result") if isinstance(reply.get("result"), dict) else None


def move_view(sock: str, session: str) -> dict | None:
    got = socket_call(sock, "cloud.place.get", {"session": session}) if sock else None
    view = got.get("move") if isinstance(got, dict) else None
    return view if isinstance(view, dict) else None


def body_of(answer: dict) -> dict:
    for key in ("result", "data"):
        if isinstance(answer.get(key), dict):
            return answer[key]
    return answer


def error_of(text: str) -> dict:
    """The CLI's JSON error ({error:{code,message,details}} or {code,message}) from stdout or stderr."""
    for line in reversed((text or "").splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if isinstance(value, dict):
                return value.get("error") if isinstance(value.get("error"), dict) else value
    return {}


def run(cli: str, env: dict, words: list, timeout: float) -> tuple[int, str, str]:
    try:
        done = subprocess.run([cli, *words], env=env, capture_output=True, text=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return 124, "", f"timed out after {timeout:.0f}s"
    return done.returncode, done.stdout.strip(), done.stderr.strip()


def parsed(text: str) -> dict:
    try:
        value = json.loads(text) if text else {}
    except ValueError:
        value = error_of(text) and {"error": error_of(text)} or {}
    return value if isinstance(value, dict) else {}


def turn(cli: str, env: dict, session: str, on: str, out: Path, tag: str) -> dict:
    """The chat's next prompt on ON (`vm:ID` or `here`), waited for: first output and wall."""
    t0 = time.monotonic()
    code, so, se = run(cli, env, ["chat", "send", session, "--on", on, "--wait", "--timeout", f"{SEND_S}s",
                                  "--json", PROMPT], SEND_S + 60)
    wall = round((time.monotonic() - t0) * 1000)
    (out / f"turn-{tag}.json").write_text(f"exit {code}\n{so}\n--- stderr\n{se[-4000:]}\n")
    answered = body_of(parsed(so)) if code == 0 else {}
    said = {"exit": code, "wall_ms": wall}
    if code != 0:
        err = error_of(so) or error_of(se)
        # A turn that ended failed (a refused login, a used-up limit) still answered: its words are the far side's
        # first output (cloud_journeys_probe.turn_said).
        if err.get("code") == "chat.turn_failed" and isinstance(err.get("details"), dict):
            answered = err["details"]
            said["reply_kind"] = "error_text"
        else:
            said.update(ok=False, why=(err.get("message") or se or so)[-400:])
            return said
    turn_ms = answered.get("turn_ms") if isinstance(answered.get("turn_ms"), dict) else {}
    first = turn_ms.get("first_output")
    said["first_output_ms"] = first if isinstance(first, int) else None
    said["turn_ms"] = turn_ms
    reply = answered.get("reply")
    said.setdefault("reply_kind", "reply" if isinstance(reply, str) and "ok" in reply.lower() else "other")
    said["reply"] = (reply if isinstance(reply, str) else "")[:120]
    for key in ("session_id", "tab_id"):
        if isinstance(answered.get(key), str):
            said[key] = answered[key]
    said["ok"] = True
    return said


def machines(cli: str, env: dict) -> tuple[list, dict]:
    code, so, _ = run(cli, env, ["cloud", "list-machines", "--json"], 90)
    said = body_of(parsed(so)) if code == 0 else {}
    rows = said.get("machines") if isinstance(said.get("machines"), list) else []
    return [r for r in rows if isinstance(r, dict)], said


def chat_machine(cli: str, env: dict, session: str) -> str | None:
    """The Cloud machine the app shows SESSION's chat on, else None: `cmux move SESSION --to here --dry-run` routes a
    chat on a Cloud machine to Bring Back Local and names that machine (agent_move_cloud.rs describe)."""
    code, so, _ = run(cli, env, ["--json", "move", session, "--to", "here", "--dry-run"], 60)
    moves = body_of(parsed(so)).get("moves") if code == 0 else None
    for m in moves if isinstance(moves, list) else []:
        if isinstance(m, dict) and m.get("path") == "bring_back" and isinstance(m.get("machine_id"), str):
            return m["machine_id"]
    return None


def bring_back(cli: str, env: dict, session: str, out: Path, tag: str) -> str:
    """Puts SESSION's chat back on this Mac when a Cloud machine still has it: what it did, in a word."""
    on = chat_machine(cli, env, session)
    if not on:
        return "here"
    code, so, se = run(cli, env, ["--json", "move", session, "--to", "here"], MOVE_S)
    (out / f"move-{tag}.json").write_text(f"exit {code}\n{so}\n--- stderr\n{se[-4000:]}\n")
    return "brought back" if code == 0 and not chat_machine(cli, env, session) else f"still on {on} (exit {code})"


def start_chat(cli: str, env: dict, folder: str, out: Path, receipt: dict, tag: str) -> str:
    """A new chat here, in `folder`, its first turn waited for: its session, or "" after three tries."""
    session, so, se = "", "", ""
    for attempt in range(1, 4):
        mode = os.environ.get("CML_MODE", "bypassPermissions")
        words = ["chat", "--on", "here", "--cwd", folder, "--name", f"move-latency-{os.getpid()}-{tag}-{attempt}",
                 *(["--mode", mode] if mode else []), "--prompt", PROMPT, "--wait", "--timeout", f"{SEND_S}s", "--json"]
        if receipt.get("harness"):
            words += ["--harness", receipt["harness"]]
        t0 = time.monotonic()
        code, so, se = run(cli, env, words, SEND_S + 60)
        (out / f"start-{tag}-{attempt}.json").write_text(f"exit {code}\n{so}\n--- stderr\n{se[-4000:]}\n")
        ans = body_of(parsed(so))
        session = ans.get("session_id") or ans.get("chat") or ""
        if not session and code != 0:
            det = (error_of(so) or error_of(se)).get("details")
            if isinstance(det, dict):
                session = det.get("session_id") or ""
        receipt.setdefault("start", {"attempt": attempt, "exit": code, "ms": round((time.monotonic() - t0) * 1000),
                                     "turn_ms": ans.get("turn_ms")})
        if session:
            return session
        if "no harnesses configured" in (so + se):
            receipt["harness"] = "chief"
            print("CML start: no Claude/Codex on this Mac; the chat runs on Chief", flush=True)
        time.sleep(3)
    print(f"CML FAIL start: no chat here ({(so or se)[-300:]})")
    return ""


def one_move(cli: str, env: dict, sock: str, session: str, to: str, out: Path, tag: str, machine: str | None) -> dict:
    """One move and the first reply after it: the row with total_ms and phases."""
    direction = "to_cloud" if to != "here" else "to_local"
    row: dict = {"direction": direction, "target": to, "session": session}
    t0 = time.monotonic()
    # `--json` first: a cmux before cmux#73999 gave a trailing one to `--timings` ("unknown option --json").
    code, so, se = run(cli, env, ["--json", "move", session, "--to", to, "--timings"], MOVE_S)
    move_ms = round((time.monotonic() - t0) * 1000)
    (out / f"move-{tag}.json").write_text(f"exit {code}\n{so}\n--- stderr\n{se[-4000:]}\n")
    answer = body_of(parsed(so))
    row.update(move_exit=code, move_ms=move_ms, move_timings=answer.get("timings"))
    moves = answer.get("moves") if isinstance(answer.get("moves"), list) else []
    if moves and isinstance(moves[0], dict):
        row["path"] = moves[0].get("path")
        row["machine"] = moves[0].get("machine_id")
        row["app_timings"] = moves[0].get("timings")
    if code != 0 or not moves:
        err = error_of(so) or error_of(se)
        row.update(ok=False, step="move", why=(err.get("message") or se or so)[-600:], code=err.get("code"))
        view = move_view(sock, session)
        if view:
            row["view"] = view
        return row
    view = move_view(sock, session)
    row["view_state"] = (view or {}).get("state")
    row["view_elapsed_ms"] = (view or {}).get("elapsedMs")
    steps: dict = {}
    split: dict = {}
    for step in (view or {}).get("steps") or []:
        if isinstance(step, dict) and isinstance(step.get("step"), str) and isinstance(step.get("ms"), int):
            steps.setdefault(step["step"], step["ms"])
            if isinstance(step.get("phases"), dict):
                split.setdefault(step["step"], step["phases"])
    row["steps_ms"] = steps
    if split:
        row["step_phases_ms"] = split
    on = "here" if direction == "to_local" else f"vm:{row.get('machine') or machine}"
    to_send = round((time.monotonic() - t0) * 1000)
    said = turn(cli, env, session, on, out, tag)
    row["turn"] = said
    row["move_to_send_ms"] = to_send
    if not said.get("ok") or not isinstance(said.get("first_output_ms"), int):
        row.update(ok=False, step="first-reply", why=said.get("why") or "the send answered no turn_ms.first_output")
        return row
    row["total_ms"] = to_send + said["first_output_ms"]
    phases = {k: steps.get(k) for k in STEPS}
    phases["cli_tail"] = max(0, move_ms - sum(v for v in steps.values() if isinstance(v, int))) if steps else None
    phases["send_gap"] = to_send - move_ms
    phases["first_reply"] = said["first_output_ms"]
    row["phases_ms"] = phases
    row["over_budget"] = row["total_ms"] > BUDGET_MS
    row["ok"] = True
    return row


def summarize(rows: list, receipt: dict, out: Path) -> dict:
    table: dict = {}
    for direction in ("to_cloud", "to_local"):
        mine = [r for r in rows if r.get("direction") == direction]
        good = [r for r in mine if r.get("ok")]
        entry = {"runs": len(mine), "ok": len(good),
                 "total_ms": {"p50": pct([r["total_ms"] for r in good], 50), "p95": pct([r["total_ms"] for r in good], 95)},
                 "move_ms": {"p50": pct([r["move_ms"] for r in good], 50), "p95": pct([r["move_ms"] for r in good], 95)},
                 "phases": {}}
        for phase in PHASES:
            vals = [r["phases_ms"].get(phase) for r in good if isinstance(r.get("phases_ms"), dict)]
            vals = [v for v in vals if isinstance(v, int)]
            entry["phases"][phase] = {"p50": pct(vals, 50), "p95": pct(vals, 95), "n": len(vals)}
        named = {p: v["p50"] for p, v in entry["phases"].items() if isinstance(v["p50"], int)}
        entry["biggest_phase"] = max(named, key=named.get) if named else None
        entry["budget_ms"] = BUDGET_MS
        entry["p95_over_budget"] = isinstance(entry["total_ms"]["p95"], int) and entry["total_ms"]["p95"] > BUDGET_MS
        table[direction] = entry
    lines = [f"# Cloud move latency ({receipt.get('backend', {}).get('name')} at "
             f"{receipt.get('backend', {}).get('api_origin')}; app {receipt.get('build')} {receipt.get('commit')})", "",
             "| phase | L->C p50 | L->C p95 | C->L p50 | C->L p95 |", "|---|---|---|---|---|"]
    def cell(v):
        return "-" if v is None else f"{v / 1000:.2f} s"
    for name, key in [("TOTAL start->first reply", "total_ms"), ("move command", "move_ms")]:
        a, b = table["to_cloud"][key], table["to_local"][key]
        lines.append(f"| {name} | {cell(a['p50'])} | {cell(a['p95'])} | {cell(b['p50'])} | {cell(b['p95'])} |")
    for phase in PHASES:
        a, b = table["to_cloud"]["phases"][phase], table["to_local"]["phases"][phase]
        lines.append(f"| {phase} | {cell(a['p50'])} | {cell(a['p95'])} | {cell(b['p50'])} | {cell(b['p95'])} |")
    lines += ["", f"runs ok: L->C {table['to_cloud']['ok']}/{table['to_cloud']['runs']}, "
                  f"C->L {table['to_local']['ok']}/{table['to_local']['runs']}; budget p95 {BUDGET_MS / 1000:.0f} s (RFD 0058)",
              f"biggest phase (p50): L->C {table['to_cloud']['biggest_phase']}, C->L {table['to_local']['biggest_phase']}"]
    (out / "summary.md").write_text("\n".join(lines) + "\n")
    (out / "summary.json").write_text(json.dumps(table, indent=2) + "\n")
    for line in lines:
        print("CML " + line, flush=True)
    return table


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True)
    ap.add_argument("--folder", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--control-socket", default="")
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--machine", choices=["own", "reuse"], default="own")
    ap.add_argument("--deadline-s", type=int, default=3000, help="stop starting new rounds after this many seconds")
    args = ap.parse_args()
    out = Path(args.out)
    (out / "runs").mkdir(parents=True, exist_ok=True)
    app = Path(args.app)
    began = time.monotonic()
    receipt: dict = {"runs": [], "prompt": PROMPT}
    # CML_HARNESS: the harness its chats start on (codex, claude), with the Mac account's own login.
    if os.environ.get("CML_HARNESS"):
        receipt["harness"] = os.environ["CML_HARNESS"]
    with open(app / "Contents" / "Info.plist", "rb") as fh:
        info = plistlib.load(fh)
    receipt.update(build=info.get("CFBundleVersion"), commit=info.get("CMUXCommit"), bundle=info.get("CFBundleIdentifier"))
    try:
        cli, env = cmv.cli_of(app, args.control_socket)
    except cmv.Rig as rig:
        print(f"CML FAIL rig: {rig}")
        return finish(receipt, out, 3)
    sock = args.control_socket or env.get("CMUX_SOCKET_PATH", "")
    print(f"CML app {receipt['build']} commit {receipt['commit']} bundle {receipt['bundle']}", flush=True)
    # The backend the copy talks to, as the app itself reads it at launch.
    code, so, _ = run(cli, env, ["--json", "cloud", "env", "get", "--cache-first"], 60)
    sel = parsed(so) if code == 0 else {}
    receipt["backend"] = {k: sel.get(k) for k in ("name", "api_origin", "stack_project_id", "backend_override")}
    print(f"CML backend {receipt['backend']}", flush=True)
    # CML_SIGNED_IN: the app is already signed in (a Mac's own NIGHTLY, not a prepared side copy).
    signed, note = (True, "app already signed in") if os.environ.get("CML_SIGNED_IN") else cmv.wait_signed_in(out)
    receipt["signed_in"] = {"ok": signed, "note": note}
    if not signed:
        print(f"CML FAIL sign-in: {note}")
        return finish(receipt, out, 3 if note.startswith("no token-store-path") else 1)
    # The chat: one here, in the folder, its first turn waited for.
    session = start_chat(cli, env, args.folder, out, receipt, "1")
    if not session:
        return finish(receipt, out, 1)
    receipt["session"] = session
    print(f"CML chat {session} started here in {receipt['start']['ms']} ms", flush=True)
    # Where it goes: a machine of this run's own (`cmux cloud new-machine`), named, moved to by its id and deleted at
    # the end, so no other run's machine is touched; --machine reuse takes the account's one machine instead.
    rows, _ = machines(cli, env)
    ids = sorted(r.get("machine_id") or r.get("id") for r in rows if (r.get("machine_id") or r.get("id")))
    receipt["machines_before"] = len(ids)
    made = None
    if args.machine == "reuse":
        if len(ids) != 1:
            print(f"CML FAIL rig: machine=reuse needs exactly one machine on the account (it has {len(ids)})")
            return finish(receipt, out, 3)
        target = ids[0]
        receipt["machine_choice"] = "reused"
    else:
        t0 = time.monotonic()
        # MOVE_TRIAL_RUN_ID (scripts/measure/move-trial.sh): the machine carries the run's id in its name and its id
        # goes to MOVE_TRIAL_LEDGER at once, so the run's cleanup (or a later reaper) deletes it whatever ends the run.
        prefix = f"{os.environ['MOVE_TRIAL_RUN_ID']}-" if os.environ.get("MOVE_TRIAL_RUN_ID") else "move-latency-"
        code, so, se = run(cli, env, ["cloud", "new-machine", "--name", f"{prefix}{os.getpid()}", "--json"], 900)
        (out / "new-machine.json").write_text(f"exit {code}\n{so}\n--- stderr\n{se[-4000:]}\n")
        said = body_of(parsed(so))
        made = said.get("machine_id") or said.get("id")
        receipt["new_machine"] = {"exit": code, "ms": round((time.monotonic() - t0) * 1000), "machine": made}
        if made and os.environ.get("MOVE_TRIAL_LEDGER"):
            with open(os.environ["MOVE_TRIAL_LEDGER"], "a") as ledger:
                ledger.write(f"{made}\n")
        if not made:
            err = error_of(so) or error_of(se)
            print(f"CML FAIL new-machine: exit {code}: {(err.get('message') or se or so)[-300:]}")
            return finish(receipt, out, 1)
        target = made
        receipt["machine_choice"] = "own"
        # The app's machine list must hold it before `cmux move --to ID` can name it.
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            rows, _ = machines(cli, env)
            if any((r.get("machine_id") or r.get("id")) == made for r in rows):
                break
            time.sleep(2)
    print(f"CML target machine {target} ({receipt['machine_choice']}; {len(ids)} on the account before)", flush=True)
    failed = 0
    try:
        for n in range(1, args.runs + 1):
            if time.monotonic() - began > args.deadline_s:
                print(f"CML stop: deadline {args.deadline_s} s reached before round {n}", flush=True)
                break
            for to in (target, "here"):
                row = one_move(cli, env, sock, session, to, out, f"{n:02d}-{'c' if to != 'here' else 'l'}", target)
                row["round"] = n
                receipt["runs"].append(row)
                (out / "runs" / f"{n:02d}-{row['direction']}.json").write_text(json.dumps(row, indent=2) + "\n")
                label = "L->C" if row["direction"] == "to_cloud" else "C->L"
                if row.get("ok"):
                    p = row["phases_ms"]
                    print(f"CML PASS {n:02d} {label} total {row['total_ms']} ms (move {row['move_ms']}, first reply "
                          f"{p['first_reply']}) steps {json.dumps(row.get('steps_ms'))}", flush=True)
                else:
                    failed += 1
                    print(f"CML FAIL {n:02d} {label} at {row.get('step')}: {row.get('why')}", flush=True)
                    # A failed leg can still leave the chat on the machine (the move landed, its first reply failed),
                    # or here after a failed bring-back: the next round starts with it here, or every later L->C
                    # refuses move.already_cloud (2026-12-03: 3 of 4 rounds lost that way).
                    row["recovered"] = bring_back(cli, env, session, out, f"{n:02d}-r")
                    print(f"CML recover {n:02d}: {row['recovered']}", flush=True)
                    # A chat that stayed on the machine would fail every later round at its move ("already runs
                    # on Cloud machine"): the next round starts from a new chat here, so one failure fails one round.
                    if row["recovered"] not in ("here", "brought back"):
                        fresh = start_chat(cli, env, args.folder, out, receipt, f"{n + 1:02d}")
                        if fresh:
                            receipt.setdefault("restarts", []).append({"round": n, "left": session, "new": fresh})
                            session = fresh
                            print(f"CML reset {n:02d}: next round on new chat {fresh}", flush=True)
                    break
            (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
            if failed >= 4:
                print("CML stop: 4 failed moves", flush=True)
                break
    finally:
        # The chat ends here, whatever happened: a chat left on the machine keeps it busy.
        if chat_machine(cli, env, session):
            run(cli, env, ["--json", "move", session, "--to", "here"], 900)
        if made:
            code, so, se = run(cli, env, ["cloud", "kill-machine", "--target", f"machine:{made}", "--yes", "--json"], 300)
            if code != 0:
                code, so, se = run(cli, env, ["cloud", "kill-machine", "--target", f"machine:{made}", "--confirm",
                                              "--json"], 300)
            receipt["machine_deleted"] = code == 0
            print(f"CML machine {made} delete exit {code}", flush=True)
    receipt["summary"] = summarize(receipt["runs"], receipt, out)
    good = sum(1 for r in receipt["runs"] if r.get("ok"))
    return finish(receipt, out, 0 if failed == 0 and good else 1)


def finish(receipt: dict, out: Path, code: int) -> int:
    receipt["exit"] = code
    (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print("CLOUD_MOVE_LATENCY " + json.dumps({k: v for k, v in receipt.items() if k != "runs"}, separators=(",", ":")))
    return code


if __name__ == "__main__":
    sys.exit(main())
