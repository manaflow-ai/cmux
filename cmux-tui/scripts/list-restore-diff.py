#!/usr/bin/env python3
"""After a kill -9 and restart of a headless cmux-tui daemon: which fields of the list-workspaces
rows differ between the tree right after the restart and the tree later, and which of those are in
the slim row."""
import json, os, signal, socket, subprocess, sys, tempfile, time, collections
BIN, N = sys.argv[1], int(sys.argv[2])
SLIM = {"ws": {"id","key","resource_id","name","title","color","icon","group","pinned","unread_count","marked_unread","kind","screens"},
        "screen": {"id","name","active","active_pane","zoomed_pane","layout","columns","panes"},
        "pane": {"id","resource_id","name","dead","active_tab","focused_at","tab_groups","tabs"},
        "tab": {"surface","kind","short_id","name","title","dead","relaunch","pinned","group","cwd","git_branch","url","conversation","notification","tab_resource_id","content_resource_id","terminal_id","terminal_incarnation","terminal_resource_id"}}
class Conn:
    def __init__(s, path):
        s.k = socket.socket(socket.AF_UNIX); s.k.settimeout(120); s.k.connect(path); s.b = b""; s.i = 1
    def call(s, cmd, **p):
        rid = s.i; s.i += 1
        s.k.sendall((json.dumps({"id": rid, "cmd": cmd, **p}) + "\n").encode())
        while True:
            while b"\n" not in s.b:
                c = s.k.recv(1 << 20)
                if not c: raise ConnectionError("closed")
                s.b += c
            line, s.b = s.b.split(b"\n", 1)
            m = json.loads(line)
            if m.get("id") == rid and "ok" in m: return m
home = tempfile.mkdtemp(prefix="lpcap", dir="/tmp")
sock, state = os.path.join(home, "s.sock"), os.path.join(home, "state")
env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home + "/.config", XDG_STATE_HOME=home + "/.local/state",
           XDG_DATA_HOME=home + "/.local/share", XDG_CACHE_HOME=home + "/.cache", SHELL="/bin/sh")
def start():
    p = subprocess.Popen([BIN, "--headless", "--session", "lpcap", "--socket", sock, "--state", state], env=env,
                         stdout=subprocess.DEVNULL, stderr=open(home + "/daemon.err", "ab"))
    for _ in range(600):
        try: return p, Conn(sock)
        except OSError: time.sleep(0.1)
    raise RuntimeError("no socket: " + open(home + "/daemon.err").read()[-2000:])
def tree(c):
    m = c.call("list-workspaces")
    if not m.get("ok"): raise RuntimeError(str(m)[:300])
    return m["data"]
def walk(a, b, level, path, out):
    for k in sorted(set(a) | set(b)):
        x, y = a.get(k), b.get(k)
        if x == y: continue
        child = {"screens": "screen", "panes": "pane", "tabs": "tab"}.get(k)
        if child and isinstance(x, list) and isinstance(y, list) and len(x) == len(y):
            for i, j in zip(x, y):
                if isinstance(i, dict) and isinstance(j, dict): walk(i, j, child, path + [k], out)
            continue
        out[(level, k, k in SLIM[level])] += 1
        ex.setdefault((level, k), (json.dumps(x)[:90], json.dumps(y)[:90]))
p, c = start()
for i in range(N):
    m = c.call("new-workspace", name=f"w{i}", cols=80, rows=24)
    if not m.get("ok"): raise RuntimeError("new-workspace: " + str(m)[:300])
time.sleep(3)
before = tree(c)
print("CAP made", len(before["workspaces"]), "workspaces; bytes", len(json.dumps(before)))
os.kill(p.pid, signal.SIGKILL); p.wait(); c.k.close()
try: os.unlink(sock)
except OSError: pass
t0 = time.time()
p, c = start()
first = tree(c)
print("CAP restart: socket+first tree after %.2f s; rows %d" % (time.time() - t0, len(first["workspaces"])))
prev = first
for wait in [0.5, 1, 2, 4, 8, 15, 30]:
    time.sleep(wait)
    now = tree(c)
    a = {w["id"]: w for w in prev["workspaces"]}; b = {w["id"]: w for w in now["workspaces"]}
    out = collections.Counter(); ex = {}
    rows = 0; slimrows = 0
    for i in set(a) & set(b):
        if a[i] != b[i]:
            rows += 1
            o = collections.Counter(); walk(a[i], b[i], "ws", [], o)
            out.update(o)
            if any(s for (_, _, s) in o): slimrows += 1
    print("CAP +%.1fs since restart: rows changed %d of %d (came %d, went %d); rows whose SLIM row changed %d; tree_rev %s" % (
        time.time() - t0, rows, len(b), len(set(b) - set(a)), len(set(a) - set(b)), slimrows, now.get("tree_revision")))
    for (lvl, k, s), n in sorted(out.items(), key=lambda kv: -kv[1]):
        print("CAP    %-6s %-28s %-9s x%d   %s -> %s" % (lvl, k, "SLIM" if s else "not-slim", n, *ex[(lvl, k)]))
    prev = now
# and against the tree from before the kill
a = {w.get("key"): w for w in before["workspaces"]}; b = {w.get("key"): w for w in prev["workspaces"]}
out = collections.Counter(); ex = {}
for i in set(a) & set(b):
    if a[i] != b[i]: walk(a[i], b[i], "ws", [], out)
print("CAP before-kill vs settled: keys kept %d of %d" % (len(set(a) & set(b)), len(a)))
for (lvl, k, s), n in sorted(out.items(), key=lambda kv: -kv[1])[:25]:
    print("CAP    %-6s %-28s %-9s x%d   %s -> %s" % (lvl, k, "SLIM" if s else "not-slim", n, *ex[(lvl, k)]))
os.kill(p.pid, signal.SIGKILL)
