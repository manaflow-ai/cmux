#!/usr/bin/env python3
"""onboarding-window-ax.sh's reader: app PID's Make cmux Yours window (identifier cmux.onboarding), read through the
host's CuaDriver at each of LOOKS seconds (comma separated) after the call, as cmuxterm-hq's onboarding walk reads it
(nightly_steps.read_tree: depth 100, 5000 elements, an 8 s walk budget, tree_format both).

  onboarding-window-ax.py PID LOOKS

Prints per look: page elements past the title bar, whether an AXWebArea is in the tree, CuaDriver's walk outcome, and
the window's CGWindow alpha, on-screen flag and layer (a window left at alpha 0 or off screen reads differently from a
page that never built its tree). Exit 0: every look after the first has page content; 1: a later look has none; 3:
nothing could be read.
"""
import json
import os
import pwd
import subprocess
import sys
import time

CUA = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
SESSION = f"owax-{os.getpid()}"
CHROME = {"close", "minimize", "zoom", "full screen"}
BARE = {"AXWindow", "AXGroup", "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXUnknown"}


def call(tool, args):
    env = {k: v for k, v in os.environ.items() if k != "CFFIXED_USER_HOME"}
    env["HOME"] = pwd.getpwuid(os.getuid()).pw_dir
    try:
        p = subprocess.run([CUA, "call", tool, json.dumps({**args, "session": SESSION})],
                           capture_output=True, text=True, timeout=40, env=env)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"error": str(e)[:200]}
    try:
        doc = json.loads(p.stdout)
    except ValueError:
        return {"error": f"rc={p.returncode} {(p.stdout + p.stderr)[:300]}"}
    return doc.get("structuredContent") if isinstance(doc.get("structuredContent"), dict) else doc


SWIFT_CG = """
import CoreGraphics
import Foundation
let pid = Int(CommandLine.arguments[1])!
let rows = (CGWindowListCopyWindowInfo([], kCGNullWindowID) as? [[String: Any]]) ?? []
var out: [String: [Any]] = [:]
for r in rows where (r[kCGWindowOwnerPID as String] as? Int) == pid {
    out[String(r[kCGWindowNumber as String] as? Int ?? 0)] = [r[kCGWindowName as String] as? String ?? "",
        r[kCGWindowAlpha as String] as? Double ?? -1, r[kCGWindowIsOnscreen as String] as? Bool ?? false,
        r[kCGWindowLayer as String] as? Int ?? -1]
}
print(String(data: try! JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
"""


def cg_windows(pid):
    """CGWindowList rows of PID (all layers, on and off screen): {number: [name, alpha, onscreen, layer]}."""
    try:
        p = subprocess.run(["/usr/bin/xcrun", "swift", "-e", SWIFT_CG, str(pid)], capture_output=True, text=True,
                           timeout=120)
        return {int(k): v for k, v in json.loads(p.stdout).items()}
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return {}


def look(pid):
    listed = call("list_windows", {"pid": pid})
    wins = listed.get("windows") or []
    cg = cg_windows(pid)
    for w in wins:
        wid = w.get("window_id")
        state = call("get_window_state", {"pid": pid, "window_id": wid, "include_screenshot": False,
                                          "max_elements": 5000, "max_depth": 100, "timeout_ms": 8000,
                                          "tree_format": "both"})
        md = state.get("tree_markdown") if isinstance(state.get("tree_markdown"), str) else ""
        if "cmux.onboarding" not in md and w.get("title") != "Make cmux Yours":
            continue
        content = 0
        for e in state.get("elements") or []:
            if not isinstance(e, dict):
                continue
            role, label = str(e.get("role") or ""), str(e.get("label") or "").strip().lower()
            if role in BARE or (role == "AXButton" and label in CHROME):
                continue
            content += 1
        outcome = {k: state.get(k) for k in ("total_element_count", "degraded_reason", "truncated",
                                             "truncation_reason", "nodes_pending", "walk_elapsed_ms", "error")
                   if state.get(k) is not None}
        name, alpha, onscreen, layer = cg.get(int(wid), ["?", -1, False, -1])
        return {"window": wid, "content": content, "webarea": int("AXWebArea" in md),
                "continue": int('"Continue"' in md or "(Continue)" in md), "md_lines": len(md.splitlines()),
                "alpha": alpha, "onscreen": int(onscreen), "layer": layer, "listed_on_screen": w.get("is_on_screen"),
                "outcome": outcome, "md_head": " | ".join(md.splitlines()[:6])[:400]}
    return {"window": None, "windows": [(w.get("window_id"), w.get("title")) for w in wins][:8],
            "cg": list(cg.values())[:8], "error": listed.get("error")}


def main():
    if len(sys.argv) != 3:
        print("usage: onboarding-window-ax.py PID LOOKS", file=sys.stderr)
        return 2
    pid, looks = int(sys.argv[1]), [float(s) for s in sys.argv[2].split(",") if s]
    t0 = time.monotonic()
    seen = []
    for at in looks:
        wait = at - (time.monotonic() - t0)
        if wait > 0:
            time.sleep(wait)  # bounded by LOOKS
        r = look(pid)
        r["t"] = round(time.monotonic() - t0, 1)
        print("OWAX " + json.dumps(r, sort_keys=True), flush=True)
        seen.append(r)
    later = [r for r in seen[1:] if r.get("window") is not None]
    if not later:
        print("OWAX verdict=unread")
        return 3
    empty = [r["t"] for r in later if r["content"] == 0]
    print(f"OWAX verdict={'title-bar-only at ' + ','.join(map(str, empty)) if empty else 'page-content'}")
    return 1 if empty else 0


if __name__ == "__main__":
    sys.exit(main())
