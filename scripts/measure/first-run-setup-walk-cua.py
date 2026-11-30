#!/usr/bin/env python3
"""first-run-setup-walk.sh's reader through the host's CuaDriver, with first-run-setup-walk.swift's verbs.

  first-run-setup-walk-cua.py BUNDLE trusted       exit 0 when CuaDriver reads the app's windows (it holds the grant)
  first-run-setup-walk-cua.py BUNDLE text          every on-screen window's accessibility text, one string a line,
                                                   then `FRSW-COUNT read=N windows=W cut=0`
  first-run-setup-walk-cua.py BUNDLE press L...    press the first AXButton titled or labelled L (first L found wins);
                                                   prints the label, exit 1 when none is found
  first-run-setup-walk-cua.py BUNDLE shot PATH     a picture of the desktop at PATH

Why: the swift reader is compiled inside the step, so it is a new binary each run and no fleet Mac has granted it
Accessibility. cmux23 2026-11-30 exited 2 at `trusted` ("no Accessibility grant for the step") before it read or
pictured any window, so the walk could not tell whether Make cmux Yours draws its Continue. A host scheduled with
--label cua-driver-granted holds CuaDriver's grants, which persona-walk.sh already uses.
A read and the press that uses its element token run under one named CuaDriver session (cmuxterm-hq
docs/handbook/a-driver-retry-reads-in-one-session-and-acts-in-another.md).
Exit: 0 done, 1 no such button, 2 usage, no grant or no app.
"""
import json
import os
import pwd
import re
import subprocess
import sys

CUA = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
LINE = re.compile(r'^\s*- (?:\[(\d+)\] )?(AX\w+)(?: "([^"]*)")?(?: \(([^)]*)\))?(.*)$')
SESSION = f"frsw-{os.getpid()}"


def fail(msg, code=2):
    print(msg, file=sys.stderr)
    sys.exit(code)


def call(tool, args):
    env = {k: v for k, v in os.environ.items() if k != "CFFIXED_USER_HOME"}
    env["HOME"] = pwd.getpwuid(os.getuid()).pw_dir  # CuaDriver's own state, not the walk's scratch HOME
    try:
        p = subprocess.run([CUA, "call", tool, json.dumps({**args, "session": SESSION})],
                           capture_output=True, text=True, timeout=30, env=env)
    except (OSError, subprocess.TimeoutExpired) as e:
        fail(f"cua-driver {tool}: {e}")
    if "permissions_pending" in p.stdout + p.stderr:
        fail(f"cua-driver {tool}: permissions_pending (no Accessibility or Screen Recording grant)")
    try:
        return json.loads(p.stdout)
    except ValueError:
        print(f"cua-driver {tool} rc={p.returncode}: {(p.stdout + p.stderr)[:400]}", file=sys.stderr)
        return {}


def app_pid(bundle):
    # The newest running instance of BUNDLE, as the swift reader picks it.
    asns = subprocess.run(["lsappinfo", "find", f"bundleid={bundle}"], capture_output=True, text=True).stdout.split()
    pids = []
    for asn in asns:
        out = subprocess.run(["lsappinfo", "info", "-only", "pid", asn], capture_output=True, text=True).stdout
        m = re.search(r'"pid"\s*=\s*(\d+)', out)
        if m:
            pids.append(int(m.group(1)))
    if not pids:
        fail(f"no running app {bundle}")
    return max(pids)


def windows(pid):
    ws = call("list_windows", {"pid": pid}).get("windows") or []
    return [w for w in ws if w.get("is_on_screen")]


def elements(pid, wid):
    doc = call("get_window_state", {"pid": pid, "window_id": wid})
    sid = doc.get("snapshot_id")
    for raw in (doc.get("tree_markdown") or "").splitlines():
        m = LINE.match(raw)
        if not m:
            continue
        index, role, title, label, rest = m.groups()
        help_ = (re.search(r'\bhelp="([^"]*)"', rest) or [None, ""])[1]
        value = (re.search(r'\bvalue="([^"]*)"', rest) or [None, ""])[1]
        yield sid, index, role, title or "", label or "", help_, value


def main():
    a = sys.argv[1:]
    if len(a) < 2:
        fail("usage: first-run-setup-walk-cua.py BUNDLE trusted|text|press LABEL...|shot PATH")
    if not os.access(CUA, os.X_OK):
        fail(f"no cua-driver at {CUA} (schedule with --label cua-driver-granted)")
    bundle, verb, rest = a[0], a[1], a[2:]
    if verb == "shot":
        call("get_desktop_state", {"screenshot_out_file": os.path.abspath(rest[0])})
        return
    pid = app_pid(bundle)
    wins = windows(pid)
    if verb == "trusted":
        for w in wins[:1]:
            list(elements(pid, w["window_id"]))  # permissions_pending exits 2 here
        print("trusted")
        return
    if verb == "press":
        for want in rest:
            for w in wins:
                for sid, index, role, title, label, _, _ in elements(pid, w["window_id"]):
                    if role == "AXButton" and index is not None and want in (title, label):
                        target = {"element_token": f"{sid}:{index}"} if sid else {"element_index": int(index)}
                        r = call("click", {"pid": pid, "window_id": w["window_id"], **target})
                        if (r.get("effect") or r.get("status")) != "refused":
                            print(want)
                            return
        sys.exit(1)
    if verb != "text":
        fail("usage: first-run-setup-walk-cua.py BUNDLE trusted|text|press LABEL...|shot PATH")
    seen, read = set(), 0
    for w in wins:
        if w.get("title") and w["title"] not in seen:
            seen.add(w["title"])
            print(w["title"])
        for _, _, role, *texts in elements(pid, w["window_id"]):
            read += 1
            for s in texts:
                if s and s not in seen:
                    seen.add(s)
                    print(s.replace("\n", " "))
    print(f"FRSW-COUNT read={read} windows={len(wins)} cut=0")


if __name__ == "__main__":
    main()
