#!/usr/bin/env python3
"""side-copy-first-start.sh's app half: selection, the sign-in popup, Cancel. Exit 0 ok, 1 product, 3 rig."""
from __future__ import annotations

import argparse
import importlib.util
import json
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmr", HERE / "cloud-mvp-nightly-readback.py")
cmr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cmr)
lkr = cmr.lkr
CANCEL = ("Cancel", "Close")
BROWSER = ('import AppKit; let u = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://cmux.com")!); '
           'print(u.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? "none")')


def all_windows() -> dict:
    rows = lkr.cua("list_windows", {}).get("windows") or []
    return {w.get("window_id"): w for w in rows if w.get("is_on_screen")}


def owner(w: dict) -> str:
    return str(w.get("app_name") or w.get("owner") or w.get("pid"))


def status(sock: str) -> dict:
    keep = ("signed_in", "restoring", "backend", "cloud_environment", "backend_label", "client_config_source",
            "cloud_unavailable", "error")
    reply = lkr.rpc(sock, "auth.status", timeout=15)
    return {k: reply.get(k) for k in keep if k in reply}


def settled(sock: str) -> dict | None:
    now = status(sock)
    return now if "signed_in" in now and not now.get("restoring") else None


def press_cancel(windows: dict) -> str | None:
    for i, w in windows.items():
        for e in cmr.nodes(w["pid"], i):
            if cmr.clickable(e) and "button" in str(e.get("role", "")).lower() and any(t in CANCEL for t in cmr.texts(e)):
                cmr.press(w["pid"], e)
                return f"{owner(w)}: {cmr.texts(e)}"
    return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    out = Path(a.out)
    first = lkr.wait_for(lambda: settled(a.socket), 120, step=1)
    if not first:
        print("SCF FAIL start: auth.status never settled", status(a.socket))
        return 1
    print("SCF first_start", json.dumps(first, sort_keys=True), flush=True)
    if first.get("cloud_environment") != "prod" or first.get("signed_in"):
        print("SCF FAIL selection: expected prod and signed out")
        return 1
    try:
        browser = subprocess.run(["xcrun", "swift", "-e", BROWSER], capture_output=True, text=True, timeout=120).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        browser = ""
    print("SCF default_browser", browser or "unknown", flush=True)
    seen = all_windows()
    print("SCF windows_before", sorted({owner(w) for w in seen.values()}))
    if not seen:
        print("SCF FAIL rig: the driver lists no window")
        return 3
    reply = lkr.rpc(a.socket, "action.run", {"action": "palette.auth.signIn"}, timeout=20)
    print("SCF sign_in", json.dumps(reply)[:300], flush=True)
    lkr.wait_for(lambda: any(i not in seen for i in all_windows()), 30, step=0.5)
    time.sleep(3)
    fresh = {i: w for i, w in all_windows().items() if i not in seen}
    lkr.cua("get_desktop_state", {"screenshot_out_file": str(out / "popup.png")})
    for w in fresh.values():
        print("SCF popup_window", json.dumps({"app": owner(w), "title": w.get("title"), "bounds": w.get("bounds")}), flush=True)
    if not fresh:
        print("SCF FAIL popup: no new window in 30 s")
        return 1
    pressed = press_cancel(fresh)
    print("SCF cancel", pressed, flush=True)
    if not pressed:
        print("SCF FAIL rig: no Cancel found")
        return 3
    time.sleep(10)
    lkr.cua("get_desktop_state", {"screenshot_out_file": str(out / "after-cancel.png")})
    left = sorted({owner(w) for i, w in all_windows().items() if i not in seen})
    last = status(a.socket)
    print("SCF after_cancel", json.dumps(last, sort_keys=True), "new_windows_left", left)
    if last.get("signed_in") is not False:
        print("SCF FAIL cancel: not signed out")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
