#!/usr/bin/env python3
"""Move entry routes: each route that moves a chat to Cloud and back, timed to first feedback, first output and done.

Leo, 2026-12-03: "Make sure we have the proper entry routes and they're all blazingly fast and reliable"

Run against a running, signed-in side copy of NIGHTLY or a dev build:
  python3 scripts/measure/move-entry-routes.py --app APP --control-socket SOCKET \
    --folder FIXTURE --existing-target MACHINE_ID --out OUTPUT
The Cloud machine must already exist and be available for the test.

  1 one chat here in a small git folder (`cmux chat --on here --wait`), and a named, existing Cloud machine
  2 ROUNDS times, for each route: to Cloud, then back here. Each move is started on a thread while the main thread
    polls `cloud.place.get {session}` on the copy's control socket every 10 ms:
      feedback_ms  the gesture to the first poll whose move view differs from the one before the gesture (the row's
                   moving state; the "Moving..." toast is set in the same synchronous step of CloudMove.perform)
      output_ms    CLI routes: the gesture to the CLI's first byte on stdout or stderr
      done_ms      the gesture to the route's return (every route waits for the result)
      landed       the chat is where it was sent, by `cmux move SESSION --to here --dry-run` (a chat on a machine
                   routes to bring_back and names it)
  3 each route's refusal: Bring Back Local of the chat while it is here, or a move of an unknown session. A
    loud refusal answers non-zero with a message; refusal_ms is its wall time.

Budgets: feedback <= 200 ms (FEEDBACK_MS). A route that never shows feedback, never lands, or refuses silently fails.

Routes: app (action.run, the palette/context menu/File menu/shortcut/header picker dispatch), cli-move (`cmux move`),
cli-cloud (`cmux cloud move|bring-back`), chat-move (`cmux chat move --on local`, acpmux placement).
For chat-move, cli-cloud stages the fixture on the named machine. The outgoing acpmux placement chooses its own
destination and can request provisioning, so the harness records that leg as skipped.

Prints MER lines and a table; result.json and summary.md in --out. Exit 0 all good, 1 a route failed, 3 the rig.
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
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmv", HERE / "chat-move-nightly-readback.py")
cmv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmv)

ROUTES = ["app", "cli-move", "cli-cloud", "chat-move"]
FEEDBACK_MS = 200
MOVE_S = 900
SEND_S = 300
POLL_S = 0.01
PROMPT = "Reply with exactly: ok"


def socket_call(path: str, method: str, params: dict, timeout: float = 15) -> tuple[dict | None, dict | None]:
    """(result, error) of one control-socket call."""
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
    except (OSError, ValueError) as exc:
        return None, {"code": "socket", "message": str(exc)}
    if not isinstance(reply, dict):
        return None, {"code": "socket", "message": "no reply"}
    if reply.get("error") or reply.get("ok") is False:
        err = reply.get("error")
        return None, err if isinstance(err, dict) else {"message": str(err or reply)}
    res = reply.get("result")
    return (res if isinstance(res, dict) else {"value": res}), None


def app_run(sock: str, params: dict, timeout: float) -> tuple[dict | None, dict | None]:
    """action.run as a person's gesture (origin user) where the socket allows it, else with its default origin."""
    res, err = socket_call(sock, "action.run", {**params, "origin": "user"}, timeout=timeout)
    if err and "origin" in json.dumps(err):
        res, err = socket_call(sock, "action.run", params, timeout=timeout)
    return res, err


def move_view(sock: str, session: str):
    got, _ = socket_call(sock, "cloud.place.get", {"session": session}, timeout=5)
    return (got or {}).get("move")


def body_of(answer: dict) -> dict:
    for key in ("result", "data"):
        if isinstance(answer.get(key), dict):
            return answer[key]
    return answer


def parsed(text: str) -> dict:
    for line in [text, *reversed((text or "").splitlines())]:
        line = (line or "").strip()
        if line.startswith("{"):
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if isinstance(value, dict):
                return value
    return {}


def run(cli: str, env: dict, words: list, timeout: float) -> tuple[int, str, str]:
    try:
        done = subprocess.run([cli, *words], env=env, capture_output=True, text=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return 124, "", f"timed out after {timeout:.0f}s"
    return done.returncode, done.stdout.strip(), done.stderr.strip()


def run_timed(cli: str, env: dict, words: list, timeout: float, t0: float) -> dict:
    """Run the CLI, noting the first byte it writes (stdout or stderr) relative to t0."""
    proc = subprocess.Popen([cli, *words], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            stdin=subprocess.DEVNULL)
    first: list = []
    chunks = {"out": [], "err": []}

    def pump(stream, key):
        while True:
            data = stream.read1(65536) if hasattr(stream, "read1") else stream.read(65536)
            if not data:
                return
            if not first:
                first.append(time.monotonic())
            chunks[key].append(data)

    threads = [threading.Thread(target=pump, args=(proc.stdout, "out"), daemon=True),
               threading.Thread(target=pump, args=(proc.stderr, "err"), daemon=True)]
    for t in threads:
        t.start()
    try:
        code = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        code = 124
    for t in threads:
        t.join(5)
    return {"exit": code, "out": b"".join(chunks["out"]).decode(errors="replace").strip(),
            "err": b"".join(chunks["err"]).decode(errors="replace").strip(),
            "output_ms": round((first[0] - t0) * 1000) if first else None}


def where(cli: str, env: dict, session: str, machine: str) -> dict:
    """{machine, tab_cloud} when SESSION's chat is on a Cloud machine, {tab_local} when here (dry-run routes)."""
    said: dict = {}
    code, so, _ = run(cli, env, ["move", session, "--to", "here", "--dry-run", "--json"], 60)
    for m in (body_of(parsed(so)).get("moves") or []) if code == 0 else []:
        if isinstance(m, dict) and m.get("path") == "bring_back":
            said.update(machine=m.get("machine_id"), tab=m.get("tab_id"))
    if not said:
        code, so, _ = run(cli, env, ["move", session, "--to", f"machine:{machine}", "--dry-run", "--json"], 60)
        for m in (body_of(parsed(so)).get("moves") or []) if code == 0 else []:
            if isinstance(m, dict) and m.get("path") == "cloud_move":
                said.update(tab=m.get("tab_id"), here=True)
    return said


def invoke(route: str, to_cloud: bool, cli: str, env: dict, sock: str, session: str, tab: str, machine: str,
           t0: float) -> dict:
    if route == "app":
        params = {"action": "cloudMove" if to_cloud else "cloudBringBack", "target": f"tab:{tab}", "wait": True}
        if to_cloud:
            params["arguments"] = {"machine": f"machine:{machine}"}
        res, err = app_run(sock, params, MOVE_S)
        return {"exit": 0 if err is None else 1, "out": json.dumps(res or {})[:2000],
                "err": json.dumps(err) if err else "", "output_ms": None}
    if route == "cli-move":
        words = ["move", session, "--to", f"machine:{machine}" if to_cloud else "here", "--json"]
    elif route == "cli-cloud":
        words = (["cloud", "move", "--target", f"tab:{tab}", "--machine", f"machine:{machine}", "--json"] if to_cloud
                 else ["cloud", "bring-back", "--target", f"tab:{tab}", "--json"])
    elif route == "chat-move":
        if to_cloud:
            raise ValueError("chat move cannot select the existing test machine")
        words = ["chat", "move", session, "--on", "local", "--json"]
    else:
        raise ValueError(route)
    return run_timed(cli, env, words, MOVE_S, t0)


def one(route: str, to_cloud: bool, cli: str, env: dict, sock: str, session: str, machine: str) -> dict:
    row: dict = {"route": route, "direction": "to_cloud" if to_cloud else "to_local"}
    at = where(cli, env, session, machine)
    at_source = bool(at.get("here")) if to_cloud else at.get("machine") == machine
    if not at_source or not at.get("tab"):
        row.update(ok=False, why=f"the chat is not where this move starts: {at}")
        return row
    tab = at.get("tab") or ""
    before = json.dumps(move_view(sock, session), sort_keys=True)
    box: dict = {}
    t0 = time.monotonic()
    worker = threading.Thread(target=lambda: box.update(invoke(route, to_cloud, cli, env, sock, session, tab,
                                                               machine, t0)), daemon=True)
    worker.start()
    feedback = None
    views = []
    while worker.is_alive():
        view = move_view(sock, session)
        now = time.monotonic()
        key = json.dumps(view, sort_keys=True)
        if feedback is None and key != before:
            feedback = round((now - t0) * 1000)
            row["first_view"] = view
        if not views or views[-1][1] != (view or {}).get("state"):
            views.append((round((now - t0) * 1000), (view or {}).get("state")))
        time.sleep(POLL_S)
    done_ms = round((time.monotonic() - t0) * 1000)
    if feedback is None and json.dumps(move_view(sock, session), sort_keys=True) != before:
        feedback = done_ms  # only seen once the route returned: as slow as done
    row.update(feedback_ms=feedback, output_ms=box.get("output_ms"), done_ms=done_ms, exit=box.get("exit"),
               states=views[:20], answer=(box.get("out") or "")[-600:], stderr=(box.get("err") or "")[-600:])
    after = where(cli, env, session, machine)
    row["landed"] = after.get("machine") == machine if to_cloud else bool(after.get("here"))
    row["fast"] = feedback is not None and feedback <= FEEDBACK_MS
    row["ok"] = row["exit"] == 0 and row["landed"]
    if not row["ok"]:
        row["why"] = (row["stderr"] or row["answer"] or "no answer")[-300:]
    return row


def refusal(route: str, cli: str, env: dict, sock: str, session: str, tab: str) -> dict:
    """Bring Back Local of a chat that is here: must answer non-zero with words, quickly."""
    t0 = time.monotonic()
    if route == "app":
        res, err = app_run(sock, {"action": "cloudBringBack", "target": f"tab:{tab}", "wait": True}, 60)
        code, text = (1, json.dumps(err)) if err else (0, json.dumps(res))
    elif route == "cli-move":
        code, so, se = run(cli, env, ["move", "no-such-session-mer", "--to", "here", "--json"], 60)
        text = se or so
    elif route == "cli-cloud":
        code, so, se = run(cli, env, ["cloud", "bring-back", "--target", f"tab:{tab}", "--json"], 60)
        text = se or so
    else:
        code, so, se = run(cli, env, ["chat", "move", "no-such-session-mer", "--on", "local", "--json"], 60)
        text = se or so
    ms = round((time.monotonic() - t0) * 1000)
    loud = code != 0 and len((text or "").strip()) > 8
    return {"route": route, "refusal_ms": ms, "exit": code, "loud": loud, "text": (text or "")[-300:]}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--app", required=True)
    ap.add_argument("--folder", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--control-socket", default="")
    ap.add_argument("--existing-target", required=True, metavar="MACHINE_ID",
                    help="Use this existing Cloud machine by ID. The harness never provisions machines.")
    ap.add_argument("--rounds", type=int, default=2)
    ap.add_argument("--routes", default=",".join(ROUTES))
    ap.add_argument("--deadline-s", type=int, default=3000)
    args = ap.parse_args()
    routes = [r for r in args.routes.split(",") if r]
    if not routes or args.rounds < 1 or args.deadline_s < 1:
        ap.error("select at least one route and use positive rounds and deadline")
    machine = args.existing_target.removeprefix("machine:")
    if not machine or machine.startswith("-") or any(ch.isspace() for ch in machine):
        ap.error("--existing-target needs an existing Cloud machine ID")
    unknown = [r for r in routes if r not in ROUTES]
    if unknown:
        print(f"MER FAIL rig: unknown routes {unknown} (known: {ROUTES})")
        return 3
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    app = Path(args.app)
    began = time.monotonic()
    receipt: dict = {"rows": [], "refusals": [], "feedback_budget_ms": FEEDBACK_MS}
    with open(app / "Contents" / "Info.plist", "rb") as fh:
        info = plistlib.load(fh)
    receipt.update(build=info.get("CFBundleVersion"), commit=info.get("CMUXCommit"))
    try:
        cli, env = cmv.cli_of(app, args.control_socket)
    except cmv.Rig as rig:
        print(f"MER FAIL rig: {rig}")
        return finish(receipt, out, 3)
    sock = args.control_socket or env.get("CMUX_SOCKET_PATH", "")
    print(f"MER app {receipt['build']} commit {receipt['commit']}", flush=True)
    signed, note = cmv.wait_signed_in(out)
    if not signed:
        print(f"MER FAIL sign-in: {note}")
        return finish(receipt, out, 3)
    code, so, se = run(cli, env, ["cloud", "list-machines", "--json"], 90)
    rows = body_of(parsed(so)).get("machines") or []
    if code != 0 or not any(isinstance(row, dict) and (row.get("machine_id") or row.get("id")) == machine
                            for row in rows):
        print(f"MER FAIL rig: existing machine {machine} could not be confirmed: {se[-300:]}", flush=True)
        return finish(receipt, out, 3)
    receipt["machine"] = machine
    if "chat-move" in routes:
        receipt["skipped"] = [{"route": "chat-move", "direction": "to_cloud",
                               "why": "the command cannot select the existing test machine"}]
    session = ""
    harness: list = []
    for attempt in range(1, 4):
        code, so, se = run(cli, env, ["chat", "--on", "here", "--cwd", args.folder, "--name",
                                      f"move-routes-{os.getpid()}-{attempt}", "--prompt", PROMPT, "--wait", "--timeout",
                                      f"{SEND_S}s", "--json", *harness], SEND_S + 60)
        ans = body_of(parsed(so))
        session = ans.get("session_id") or ans.get("chat") or ""
        if session:
            break
        if "no harnesses configured" in (so + se):
            harness = ["--harness", "chief"]
        time.sleep(3)
    if not session:
        print(f"MER FAIL start: no chat here ({(so or se)[-300:]})")
        return finish(receipt, out, 1)
    receipt["session"] = session
    print(f"MER chat {session}, machine {machine}", flush=True)
    failed = 0
    try:
        tab = where(cli, env, session, machine).get("tab") or ""
        for route in routes:
            r = refusal(route, cli, env, sock, session, tab)
            receipt["refusals"].append(r)
            print(f"MER {'PASS' if r['loud'] else 'FAIL'} refusal {route} {r['refusal_ms']} ms exit {r['exit']}: "
                  f"{r['text'][:160]}", flush=True)
            failed += 0 if r["loud"] else 1
        for n in range(1, args.rounds + 1):
            for route in routes:
                if time.monotonic() - began > args.deadline_s:
                    print("MER stop: deadline", flush=True)
                    raise StopIteration
                for to_cloud in (True, False):
                    if route == "chat-move" and to_cloud:
                        staged = one("cli-cloud", True, cli, env, sock, session, machine)
                        if not staged.get("ok"):
                            print(f"MER FAIL staging chat-move: {staged.get('why')}", flush=True)
                            failed += 1
                            break
                        continue
                    row = one(route, to_cloud, cli, env, sock, session, machine)
                    row["round"] = n
                    receipt["rows"].append(row)
                    (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
                    arrow = "L->C" if to_cloud else "C->L"
                    print(f"MER {'PASS' if row.get('ok') else 'FAIL'} {n} {route} {arrow} feedback "
                          f"{row.get('feedback_ms')} ms output {row.get('output_ms')} ms done {row.get('done_ms')} ms "
                          f"landed {row.get('landed')}{'' if row.get('ok') else ': ' + str(row.get('why'))[:200]}",
                          flush=True)
                    if not row.get("ok") or not row.get("fast"):
                        failed += 1
                    if not row.get("ok"):
                        # Put the chat back here before the next route, whatever this one left.
                        if where(cli, env, session, machine).get("machine") == machine:
                            run(cli, env, ["move", session, "--to", "here", "--json"], MOVE_S)
                        break
    except StopIteration:
        failed += 1
    finally:
        at = where(cli, env, session, machine)
        if at.get("machine") == machine:
            run(cli, env, ["move", session, "--to", "here", "--json"], MOVE_S)
            at = where(cli, env, session, machine)
        receipt["fixture_stopped"] = False
        if at.get("here"):
            code, _, _ = run(cli, env, ["agent", "stop", session, "--if-idle", "--json"], 60)
            receipt["fixture_stopped"] = code == 0
        if not receipt["fixture_stopped"]:
            print(f"MER FAIL cleanup: fixture {session} remains for inspection", flush=True)
            failed += 1
    summarize(receipt, out)
    return finish(receipt, out, 0 if failed == 0 and receipt["rows"] else 1)


def pct(values: list, q: float):
    xs = sorted(v for v in values if isinstance(v, (int, float)))
    return xs[max(0, math.ceil(q / 100 * len(xs)) - 1)] if xs else None


def summarize(receipt: dict, out: Path) -> None:
    lines = ["| route | direction | runs | landed | feedback p50 / max ms | output p50 ms | done p50 / max ms |",
             "|---|---|---|---|---|---|---|"]
    table = []
    for route in ROUTES:
        for direction in ("to_cloud", "to_local"):
            rows = [r for r in receipt["rows"] if r["route"] == route and r["direction"] == direction]
            if not rows:
                continue
            fb = [r.get("feedback_ms") for r in rows]
            done = [r.get("done_ms") for r in rows]
            cell = {"route": route, "direction": direction, "runs": len(rows),
                    "landed": sum(1 for r in rows if r.get("landed")),
                    "feedback_p50": pct(fb, 50), "feedback_max": pct(fb, 100),
                    "output_p50": pct([r.get("output_ms") for r in rows], 50),
                    "done_p50": pct(done, 50), "done_max": pct(done, 100),
                    "feedback_missing": sum(1 for v in fb if v is None)}
            table.append(cell)
            lines.append(f"| {route} | {direction} | {cell['runs']} | {cell['landed']} | {cell['feedback_p50']} / "
                         f"{cell['feedback_max']} | {cell['output_p50']} | {cell['done_p50']} / {cell['done_max']} |")
    lines += ["", "| route | refusal ms | loud |", "|---|---|---|"]
    lines += [f"| {r['route']} | {r['refusal_ms']} | {r['loud']} |" for r in receipt["refusals"]]
    for skipped in receipt.get("skipped", []):
        lines.append(f"\nSkipped {skipped['route']} {skipped['direction']}: {skipped['why']}.")
    receipt["summary"] = table
    (out / "summary.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines), flush=True)


def finish(receipt: dict, out: Path, code: int) -> int:
    receipt["exit"] = code
    (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print("MOVE_ENTRY_ROUTES " + json.dumps({k: v for k, v in receipt.items() if k != "rows"}, separators=(",", ":")))
    return code


if __name__ == "__main__":
    sys.exit(main())
