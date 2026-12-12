#!/usr/bin/env python3
"""settings-switch-ax.sh's reader: opens Settings > General on the side copy NAME, then reads every window of app PID
through the host's CuaDriver (depth 100, 5000 elements) and prints what names "Start Agent from Any App".

  settings-switch-ax.py PID SIDE_SCRIPT NAME
"""
import collections
import json
import os
import pwd
import subprocess
import sys
import time

CUA = "/Applications/CuaDriver.app/Contents/MacOS/cua-driver"
SESSION = f"ssax-{os.getpid()}"
WANT = "start agent from any app"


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


def sock_call(path, method, params):
    """One newline-delimited JSON call on the app's control socket; its reply (or the error) as text."""
    import socket
    try:
        c = socket.socket(socket.AF_UNIX)
        c.settimeout(15)
        c.connect(path)
        c.sendall((json.dumps({"id": 1, "method": method, "params": params}) + "\n").encode())
        data = c.recv(65536).decode(errors="replace")
        c.close()
        return data.strip()[:300]
    except OSError as e:
        return f"error {e}"


def side_socket(side, name):
    p = subprocess.run([side, "socket", name], capture_output=True, text=True, timeout=30)
    return p.stdout.strip()


def read(pid, tag):
    found, roles, hits = False, collections.Counter(), []
    for w in (call("list_windows", {"pid": pid}).get("windows") or []):
        st = call("get_window_state", {"pid": pid, "window_id": w.get("window_id"), "include_screenshot": False,
                                       "max_elements": 5000, "max_depth": 100, "timeout_ms": 8000,
                                       "tree_format": "both"})
        els = [e for e in st.get("elements") or [] if isinstance(e, dict)]
        roles.update(str(e.get("role")) for e in els)
        for e in els:
            blob = json.dumps(e).lower()
            if WANT in blob:
                hits.append({k: e.get(k) for k in ("role", "subrole", "label", "title", "value", "identifier", "description")
                             if e.get(k) is not None})
        labels = [str(e.get("label") or "")[:40] for e in els if e.get("role") in ("AXCheckBox", "AXSwitch")]
        print(f"SSAX {tag} window={w.get('window_id')} title={w.get('title')!r} elements={len(els)} "
              f"switches={labels[:12]}", flush=True)
    print(f"SSAX {tag} roles={dict(roles.most_common(12))}", flush=True)
    print(f"SSAX {tag} hits={json.dumps(hits)[:1200]}", flush=True)
    return hits


def main():
    pid, side, name = int(sys.argv[1]), sys.argv[2], sys.argv[3]
    time.sleep(20)  # the app finishes launching; bounded
    sock = side_socket(side, name)
    print(f"SSAX open settings.open general: {sock_call(sock, 'settings.open', {'section': 'general'})}", flush=True)
    time.sleep(3)
    pid_wins = call("list_windows", {"pid": pid}).get("windows") or []
    if not any("ettings" in str(w.get("title")) for w in pid_wins):
        # the person's own route: the app's Settings key
        print(f"SSAX open key cmd+comma: {json.dumps(call('hotkey', {'pid': pid, 'keys': ['cmd', ','], 'delivery_mode': 'foreground', 'window_id': (pid_wins[0].get('window_id') if pid_wins else None)}))[:200]}", flush=True)
    hits = []
    for tag, wait in (("t+5", 5), ("t+15", 10)):
        time.sleep(wait)
        hits = read(pid, tag)
    ok = any(h.get("role") in ("AXCheckBox", "AXSwitch") for h in hits)
    print(f"SSAX verdict={'switch-found' if ok else ('named-not-switch' if hits else 'absent')}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
