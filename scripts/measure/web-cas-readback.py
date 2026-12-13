#!/usr/bin/env python3
"""The app half of scripts/measure/web-cas-readback.sh (RFD 0166 F4): a NIGHTLY side instance takes its web update by cas/1.

    web-cas-readback.py prepare --config DIR [--channel every-merge|nightly]
    web-cas-readback.py run --app APP --pid-file F --out DIR [--control-socket SOCK] [--dmg URL] [--channel NAME]

`prepare` (before the copy launches) writes the copy's own cmux-next.json: `updates.webCas: true` and
`updates.web: CHANNEL`, so the launch check already runs with cas/1 on.

`run` uses the NIGHTLY's release control methods only (a NIGHTLY has no debug.* methods):
  1. `settings.get` reads `updates.webCas` back (it must be true: else the file was not read)
  2. `updates.web.status` until the launch check settles, then `updates.web.check`
  3. `updates.web.status` until `last_fetch` names the update taken (or the check refused or failed)
The receipt is one line, `WEB_CAS_READBACK {json}`: the build, the pointer key, `by` (cas or archive), the cas report
(tree_bytes, chunks, reused, ranges, range_bytes, meta_bytes), `cas_miss`, archive_bytes, and wire_pct (range plus
meta bytes over the archive's size). Exit 0 only when `by` is cas; 1 on an archive fetch; 3 when nothing was fetched.
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import time
from pathlib import Path


def say(*parts):
    print(*parts, flush=True)


def rpc(path: str, method: str, params: dict | None = None, timeout: float = 30) -> dict:
    """One newline-JSON request on the copy's control socket: its result, or {"error": ...}."""
    try:
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.settimeout(timeout)
        conn.connect(path)
        conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = conn.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        conn.close()
        reply = json.loads(buf)
    except (OSError, ValueError) as error:
        return {"error": str(error), "unreachable": True}
    if reply.get("ok"):
        result = reply.get("result")
        return result if isinstance(result, dict) else {"value": result}
    return {"error": reply.get("error")}


def wait_for(probe, seconds: float, step: float = 0.5):
    deadline = time.monotonic() + seconds
    while True:
        value = probe()
        if value or time.monotonic() > deadline:
            return value
        time.sleep(step)


def prepare(config: Path, channel: str) -> int:
    config.mkdir(parents=True, exist_ok=True)
    settings = config / "cmux-next.json"
    root = {}
    if settings.is_file() and settings.read_text().strip():
        try:
            root = json.loads(settings.read_text())
        except ValueError as error:
            say(f"web-cas-readback: {settings} is not plain JSON ({error}); refusing to rewrite it")
            return 3
    updates = root.setdefault("updates", {})
    updates["webCas"] = True
    updates["web"] = channel
    settings.write_text(json.dumps(root, indent=2) + "\n")
    say(f"prepared {settings}: updates.webCas = true, updates.web = {channel}")
    return 0


def plist_value(app: Path, key: str) -> str | None:
    import plistlib
    try:
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            value = plistlib.load(handle).get(key)
    except (OSError, ValueError):
        return None
    return str(value) if value is not None else None


def settled(status: dict) -> bool:
    phase = status.get("phase")
    return bool(status.get("available")) and phase not in ("checking", "downloading") and status.get("last_check") is not None


def run(args) -> int:
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    app = Path(args.app)
    receipt = {"rfd": "0166", "row": "F4", "dmg": args.dmg, "channel": args.channel,
               "build": plist_value(app, "CFBundleVersion"), "bundle": plist_value(app, "CFBundleIdentifier")}

    def finish(code: int, **fields) -> int:
        receipt.update(fields)
        (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
        say("WEB_CAS_READBACK " + json.dumps(receipt, separators=(",", ":")))
        return code

    pid = wait_for(lambda: Path(args.pid_file).is_file() and Path(args.pid_file).read_text().strip(), 60)
    if not pid:
        return finish(3, error="the copy wrote no pid")
    sock = args.control_socket
    if not wait_for(lambda: sock and os.path.exists(sock) and "pid" in rpc(sock, "system.identify", timeout=5), 120, 1):
        return finish(3, error=f"no control socket at {sock}")

    cas_setting = rpc(sock, "settings.get", {"path": "updates.webCas"}, timeout=10)
    receipt["webCas_setting"] = cas_setting.get("value", cas_setting)
    if cas_setting.get("value") is not True:
        return finish(3, error="updates.webCas did not read back true")

    started = time.monotonic()
    status = wait_for(lambda: (lambda s: s if settled(s) else None)(rpc(sock, "updates.web.status")), 300, 1) or {}
    receipt["launch_status"] = status
    if not status.get("available"):
        return finish(3, error="web updates unavailable in the copy", status=status)
    check = rpc(sock, "updates.web.check", timeout=10)
    receipt["check_reply_pending"] = check.get("pending")

    def fetched():
        current = rpc(sock, "updates.web.status")
        if not settled(current):
            return None
        last = current.get("last_fetch")
        if last or current.get("last_refusal") or str(current.get("phase", "")).startswith("failed"):
            return current
        return None

    status = wait_for(fetched, 600, 1) or rpc(sock, "updates.web.status")
    seconds = round(time.monotonic() - started, 1)
    (out / "status.json").write_text(json.dumps(status, indent=2) + "\n")
    last = status.get("last_fetch")
    if not last:
        return finish(3, seconds=seconds, error="no last_fetch", phase=status.get("phase"),
                      last_refusal=status.get("last_refusal"), active=status.get("active"))
    report = last.get("cas") or {}
    archive = last.get("archive_bytes") or 0
    wire = (report.get("range_bytes") or 0) + (report.get("meta_bytes") or 0)
    fields = {"seconds": seconds, "key": last.get("key"), "by": last.get("by"), "cas": last.get("cas"),
              "cas_miss": last.get("cas_miss"), "archive_bytes": archive,
              "wire_bytes": wire if last.get("by") == "cas" else archive,
              "wire_pct": round(100.0 * wire / archive, 1) if last.get("by") == "cas" and archive else None,
              "active": status.get("active"), "served": status.get("served")}
    return finish(0 if last.get("by") == "cas" else 1, **fields)


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    prep = sub.add_parser("prepare")
    prep.add_argument("--config", required=True)
    prep.add_argument("--channel", default="every-merge", choices=["every-merge", "nightly"])
    go = sub.add_parser("run")
    go.add_argument("--app", required=True)
    go.add_argument("--pid-file", required=True)
    go.add_argument("--control-socket", required=True)
    go.add_argument("--out", required=True)
    go.add_argument("--dmg", default="")
    go.add_argument("--channel", default="every-merge")
    args = parser.parse_args()
    if args.cmd == "prepare":
        return prepare(Path(args.config), args.channel)
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
