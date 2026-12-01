#!/usr/bin/env python3
"""Child processes and new file-system paths per minute of the app's Cloud API calls, before and after this change.

Before: each `cloud.<call>` was a `cmux cloud api` child with its stdout in an unlinked `mkstemp` file under the
temporary directory (CloudMachineIO.run's TemporaryOutput, `cmux-machine-io.XXXXXX`). After: the same operation
on the app's one long-lived daemon connection (CloudAPISocketCall), no child and no file. Both arms send the same
`cloud.owner.op` at the same rate (default 12 a second, what a NIGHTLY sent on 2026-11-30: 98 children
in 6 to 9 s) to a private headless daemon of this tree's cmux-tui, with an API base that refuses at once
(`http://127.0.0.1:9`), as the NIGHTLY's calls failed in under 3 ms. While each arm runs, fsevents_churn.py (an
FSEvents counter beside this script, or at FSEVENTS_CHURN) counts the distinct new paths FSEvents reports.

    cloud-api-churn.py --cli PATH [--seconds 60] [--rate 12] [--churn PATH]

Prints one CLOUD_API_CHURN {json} line: per arm, the calls sent, children started, new paths (all, and under the
temporary directory) and the same per minute. Exit 0 when both arms ran, 3 when the rig could not run.
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid

API = "http://127.0.0.1:9"


def request(call_id: str) -> dict:
    return {"call": "owner.op", "api": API, "auth": "owner", "credential": "measure-credential", "app_version": "measure",
            "args": {"route": "read", "body_json": json.dumps({"op": "chief.list", "params": {}}), "client_version": "measure"},
            "_id": call_id}


def churn_in_background(churn: str, seconds: float) -> tuple[subprocess.Popen, str]:
    out = tempfile.mktemp(prefix="cloud-api-churn-fsevents-", suffix=".json", dir="/tmp")
    proc = subprocess.Popen([sys.executable, "-I", churn, "--seconds", str(seconds), "--json", "--no-memory", "--top", "40",
                             "--depth", "3"], stdout=open(out, "w"), stderr=subprocess.DEVNULL)
    time.sleep(1.0)  # the stream is open before the arm starts
    return proc, out


def churn_result(proc: subprocess.Popen, out: str) -> dict:
    proc.wait(timeout=120)
    try:
        with open(out) as handle:
            doc = json.load(handle).get("churn", {})
    finally:
        os.unlink(out)
    tmp = os.path.realpath(tempfile.gettempdir())
    under_tmp = sum(row["distinct"] for row in doc.get("by_distinct", [])
                    if os.path.realpath(row["dir"]).startswith(tmp) or row["dir"].startswith("/private/var/folders"))
    return {"seconds": doc.get("seconds"), "distinct_paths": doc.get("distinct_paths"), "under_tmp": under_tmp,
            "events": doc.get("events"), "top": [(r["dir"], r["distinct"]) for r in doc.get("by_distinct", [])[:5]]}


def arm_before(cli: str, sock: str, seconds: float, rate: float) -> dict:
    """The shipped NIGHTLY: a child per call, stdout into an unlinked mkstemp file in the temporary directory."""
    children = 0
    end = time.monotonic() + seconds
    running: list[subprocess.Popen] = []
    while time.monotonic() < end:
        tick = time.monotonic()
        fd, path = tempfile.mkstemp(prefix="cmux-machine-io.", dir=tempfile.gettempdir())
        os.unlink(path)
        proc = subprocess.Popen([cli, "--socket", sock, "cloud", "api"], stdin=subprocess.PIPE, stdout=fd,
                                stderr=subprocess.DEVNULL)
        os.close(fd)
        proc.stdin.write(json.dumps(request(str(children))).encode())
        proc.stdin.close()
        running.append(proc)
        children += 1
        running = [p for p in running if p.poll() is None]
        time.sleep(max(0.0, 1.0 / rate - (time.monotonic() - tick)))
    for proc in running:
        proc.wait(timeout=30)
    return {"calls": children, "children": children}


def arm_after(sock: str, seconds: float, rate: float) -> dict:
    """This PR: the same operation on one long-lived connection to the daemon, as DaemonConnection sends it."""
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.connect(sock)
    answered = {"n": 0, "ok": 0}
    stop = threading.Event()

    def reader():
        buffer = b""
        conn.settimeout(1.0)
        while not stop.is_set() or answered["n"] < sent["n"]:
            try:
                chunk = conn.recv(65536)
            except socket.timeout:
                if stop.is_set():
                    break
                continue
            if not chunk:
                break
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if message.get("type") == "response" or "ok" in message:
                    answered["n"] += 1
                    answered["ok"] += 1 if "error" in message or message.get("ok") is not None else 0

    sent = {"n": 0}
    thread = threading.Thread(target=reader, daemon=True)
    thread.start()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        tick = time.monotonic()
        call = request(str(sent["n"]))
        params = {"machine": "current", "session": "current", "api": call["api"], "auth": call["auth"],
                  "access_token": call["credential"], "local_only": False, "args": call["args"],
                  "app_version": call["app_version"]}
        line = {"protocol": "cmux.protocol/2", "type": "request", "id": str(sent["n"] + 1), "operation": "cloud.owner.op",
                "params": params, "idempotency_key": str(uuid.uuid4())}
        conn.sendall(json.dumps(line).encode() + b"\n")
        sent["n"] += 1
        time.sleep(max(0.0, 1.0 / rate - (time.monotonic() - tick)))
    stop.set()
    thread.join(timeout=30)
    conn.close()
    return {"calls": sent["n"], "children": 0, "answered": answered["n"]}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", required=True, help="this tree's cmux-tui (it serves `cloud api`)")
    ap.add_argument("--seconds", type=float, default=60.0)
    ap.add_argument("--rate", type=float, default=12.0)
    ap.add_argument("--churn", default=os.environ.get("FSEVENTS_CHURN",
                                                      os.path.join(os.path.dirname(__file__), "fsevents_churn.py")))
    args = ap.parse_args()
    if not os.path.exists(args.churn):
        print(f"cloud-api-churn: no fsevents_churn.py at {args.churn}", file=sys.stderr)
        return 3
    state = tempfile.mkdtemp(prefix="cac-", dir="/tmp")
    session = f"cac-{uuid.uuid4().hex[:8]}"
    sock = os.path.join(state, "d.sock")
    daemon = subprocess.Popen([args.cli, "--headless", "--session", session, "--socket", sock],
                              env={**os.environ, "CMUX_TUI_STATE_DIR": state}, stdout=subprocess.DEVNULL,
                              stderr=open(os.path.join(state, "daemon.log"), "w"))
    try:
        for _ in range(200):
            if os.path.exists(sock):
                break
            time.sleep(0.1)
        else:
            print("cloud-api-churn: the daemon made no socket", file=sys.stderr)
            return 3
        result = {"rate_per_s": args.rate, "seconds": args.seconds}
        for name, run in (("before", lambda: arm_before(args.cli, sock, args.seconds, args.rate)),
                          ("after", lambda: arm_after(sock, args.seconds, args.rate))):
            proc, out = churn_in_background(args.churn, args.seconds + 4)
            started = time.monotonic()
            arm = run()
            arm["elapsed_s"] = round(time.monotonic() - started, 1)
            arm["fsevents"] = churn_result(proc, out)
            minutes = arm["elapsed_s"] / 60.0
            arm["children_per_min"] = round(arm["children"] / minutes)
            arm["new_paths_per_min"] = round((arm["fsevents"]["distinct_paths"] or 0) / ((arm["fsevents"]["seconds"] or 60) / 60.0))
            arm["new_tmp_paths_per_min"] = round(arm["fsevents"]["under_tmp"] / ((arm["fsevents"]["seconds"] or 60) / 60.0))
            result[name] = arm
            print(f"CAC {name}: {arm['calls']} calls, {arm['children']} children ({arm['children_per_min']}/min), "
                  f"{arm['fsevents']['distinct_paths']} new paths ({arm['new_paths_per_min']}/min), "
                  f"{arm['fsevents']['under_tmp']} under the temporary directory ({arm['new_tmp_paths_per_min']}/min)",
                  flush=True)
            time.sleep(5)
        print("CLOUD_API_CHURN " + json.dumps(result))
        return 0
    finally:
        daemon.terminate()
        try:
            daemon.wait(timeout=10)
        except subprocess.TimeoutExpired:
            daemon.kill()


if __name__ == "__main__":
    sys.exit(main())
