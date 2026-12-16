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
            m = json.loads(line); s.last = len(line) + 1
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
for wait in [0.5, 2, 8]:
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
# The pair's trigger: a phone holds a snapshot cursor, then terminals start in a third of the
# workspaces (a parked tab starts on its first need: `read-screen` here, an attach on the Mac app).
ph = Conn(sock)
caps = ["list-workspaces-%s-v1" % n for n in ("known", "limit", "page", "omit-empty", "slim", "snapshot")]
print("CAP phone set-client-info", ph.call("set-client-info", name="iPhone", kind="ios", capabilities=caps).get("ok"))
page = ph.call("list-workspaces", limit=80, snapshot=True)
d = page["data"]; cur = {"epoch": d.get("epoch"), "seq": d.get("seq")}
print("CAP snapshot first page: rows %d bytes %d cursor %s next %s" % (len(d.get("workspaces", [])), ph.last, cur, d.get("next")))
# A second phone reads the second slim row (`list-workspaces-slim-v2`): no terminal identity in
# the row, a parked tab read as the tab it becomes.
ph2 = Conn(sock)
print("CAP v2 phone set-client-info", ph2.call("set-client-info", name="iPhone", kind="ios", capabilities=caps + ["list-workspaces-slim-v2"]).get("ok"))
page2 = ph2.call("list-workspaces", limit=80, snapshot=True)
d2 = page2["data"]; cur2 = {"epoch": d2.get("epoch"), "seq": d2.get("seq")}
print("CAP v2 snapshot first page: rows %d bytes %d" % (len(d2.get("workspaces", [])), ph2.last))
def size(w): return len(json.dumps(w, separators=(",", ":")))
def first_tab(w): return w["screens"][0]["panes"][0]["tabs"][0]
parked1 = {w["id"]: w for w in d.get("workspaces", [])}; parked2 = {w["id"]: w for w in d2.get("workspaces", [])}
idle = ph.call("list-workspaces", since=cur, limit=80)
print("CAP catch-up with nothing started: bytes %d rows %d" % (ph.last, len(idle["data"].get("changed") or [])))
pre = tree(c)
rows = [w for w in pre["workspaces"] if str(w.get("name", "")).startswith("w")]
third = rows[::3]
t1 = time.time(); woke = 0; errs = collections.Counter()
for w in third:
    tab = w["screens"][0]["panes"][0]["tabs"][0]
    m = c.call("read-screen", surface=tab["surface"])
    if m.get("ok"): woke += 1
    else: errs[str(m.get("error"))[:80]] += 1
print("CAP read-screen on the first tab of %d of %d workspaces: ok %d in %.1f s; errors %s" % (len(third), len(rows), woke, time.time() - t1, dict(errs)))
time.sleep(3)
post = tree(c)
a = {w["id"]: w for w in pre["workspaces"]}; b = {w["id"]: w for w in post["workspaces"]}
out = collections.Counter(); ex = {}; changed = 0; slimrows = 0
for i in set(a) & set(b):
    if a[i] != b[i]:
        changed += 1
        o = collections.Counter(); walk(a[i], b[i], "ws", [], o); out.update(o)
        if any(s for (_, _, s) in o): slimrows += 1
print("CAP after the starts: whole rows changed %d (came %d, went %d); rows whose SLIM row changed %d" % (
    changed, len(set(b) - set(a)), len(set(a) - set(b)), slimrows))
for (lvl, k, s), n in sorted(out.items(), key=lambda kv: -kv[1]):
    print("CAP    %-6s %-28s %-9s x%d   %s -> %s" % (lvl, k, "SLIM" if s else "not-slim", n, *ex[(lvl, k)]))
up = ph.call("list-workspaces", since=cur, limit=80)
ud = up.get("data", {}); got = ud.get("changed") or ud.get("workspaces") or []
per = (ph.last / len(got)) if got else 0
print("CAP catch-up since the snapshot (slim reader): ok %s bytes %d rows %d (%.0f bytes/row) keys %s since_stale %s" % (
    up.get("ok"), ph.last, len(got), per, sorted(ud), ud.get("since_stale")))
print("CAP scaled to 1,002 workspaces with a third started: %.0f KB" % (per * 334 / 1000.0))
if got:
    print("CAP one catch-up row:", json.dumps(got[0])[:900])
    # what a slim row weighs per field group
    tabs = [t for w in got for sc in w.get("screens", []) for pn in sc.get("panes", []) for t in pn.get("tabs", [])]
    def weight(objs, keys): return sum(len(json.dumps({k: o[k]}, separators=(",", ":"))) - 1 for o in objs for k in keys if k in o) / max(len(got), 1)
    scr = [sc for w in got for sc in w.get("screens", [])]; pns = [pn for sc in scr for pn in sc.get("panes", [])]
    print("CAP bytes per row: tab terminal_id/incarnation/resource_id %.0f; tab surface/short_id/tab_resource_id/content_resource_id %.0f; tab dead/relaunch/cwd %.0f; screen id/active_pane/zoomed_pane/layout/columns %.0f; pane id/resource_id/active_tab/focused_at %.0f; whole row %.0f" % (
        weight(tabs, ["terminal_id", "terminal_incarnation", "terminal_resource_id"]),
        weight(tabs, ["surface", "short_id", "tab_resource_id", "content_resource_id"]),
        weight(tabs, ["dead", "relaunch", "cwd"]),
        weight(scr, ["id", "active_pane", "zoomed_pane", "layout", "columns"]),
        weight(pns, ["id", "resource_id", "active_tab", "focused_at"]),
        sum(len(json.dumps(w, separators=(",", ":"))) for w in got) / len(got)))
up2 = ph2.call("list-workspaces", since=cur2, limit=80)
ud2 = up2.get("data", {}); got2 = ud2.get("changed") or ud2.get("workspaces") or []
print("CAP v2 catch-up since the snapshot: ok %s bytes %d rows %d since_stale %s" % (up2.get("ok"), ph2.last, len(got2), ud2.get("since_stale")))
# One row before and after its lazy start, as each reader gets it (a fresh first page each).
started = {w["id"] for w in third}
for label, extra, parked in (("v1", [], parked1), ("v2", ["list-workspaces-slim-v2"], parked2)):
    f = Conn(sock); f.call("set-client-info", name="iPhone", kind="ios", capabilities=caps + extra)
    now = {w["id"]: w for w in f.call("list-workspaces", limit=80, snapshot=True)["data"].get("workspaces", [])}
    both = [i for i in parked if i in now and i in started]
    still = [i for i in parked if i in now and i not in started]
    if not both: print("CAP", label, "no started row on the first page"); continue
    avg = lambda ids, rows: sum(size(rows[i]) for i in ids) / max(len(ids), 1)
    print("CAP %s row bytes: parked %.0f -> started %.0f over %d rows (rows that differ %d); never started %.0f -> %.0f over %d rows (differ %d)" % (
        label, avg(both, parked), avg(both, now), len(both), sum(parked[i] != now[i] for i in both),
        avg(still, parked), avg(still, now), len(still), sum(parked[i] != now[i] for i in still)))
    i = both[0]
    print("CAP %s tab parked : %s" % (label, json.dumps(first_tab(parked[i]), separators=(",", ":"))))
    print("CAP %s tab started: %s" % (label, json.dumps(first_tab(now[i]), separators=(",", ":"))))
# `terminal-by-tab-v1`: the v2 reader's tab id finds the terminal that started after its list.
tab = first_tab(parked2[[i for i in parked2 if i in started][0]]) if any(i in started for i in parked2) else None
if tab:
    r = ph2.call("resolve-terminal", tab=tab["tab_resource_id"]); rd = r.get("data") or {}
    print("CAP resolve-terminal by tab: ok %s surface %s (row's %s) lifecycle %s terminal_id %s tabs %s error %s" % (
        r.get("ok"), rd.get("surface"), tab.get("surface"), rd.get("lifecycle"), bool(rd.get("terminal_id")), rd.get("tabs"), r.get("error")))
    never = [parked2[i] for i in parked2 if i not in started]
    if never:
        n = ph2.call("resolve-terminal", tab=first_tab(never[0])["tab_resource_id"]); nd = n.get("data") or {}
        print("CAP resolve-terminal by tab, shell not started: ok %s surface %s lifecycle %s error %s" % (n.get("ok"), nd.get("surface"), nd.get("lifecycle"), n.get("error")))
    x = ph2.call("close-terminal", tab=tab["tab_resource_id"]); xd = x.get("data") or {}
    print("CAP close-terminal by tab: ok %s closed %s same terminal %s error %s" % (x.get("ok"), xd.get("closed"), xd.get("terminal_id") == rd.get("terminal_id"), x.get("error")))
# A daemon restart under a phone that holds the whole list (`list-workspaces-have-v1`): what it
# costs to be current again, read as pages (today) and asked with `have`.
def pages(conn):
    rows, total, after, sid = [], 0, 0, True
    while True:
        m = conn.call("list-workspaces", limit=80, after=after, snapshot=sid)
        if not m.get("ok"): raise RuntimeError("page: " + str(m)[:300])
        d = m["data"]; total += conn.last; rows += d.get("workspaces", [])
        if after == 0: first = d
        if d.get("next") is None: return rows, total, first
        after = d["next"]; sid = d.get("snapshot", sid)
digest_caps = caps + ["list-workspaces-slim-v2", "list-workspaces-row-digest-v1"]
h = Conn(sock); h.call("set-client-info", name="iPhone", kind="ios", capabilities=digest_caps)
held, held_bytes, first = pages(h)
cursor = {"epoch": first.get("epoch"), "seq": first.get("seq")}
print("CAP have: before the restart the phone read %d rows in %d bytes; rows with a digest %d" % (len(held), held_bytes, sum(1 for w in held if w.get("h"))))
os.kill(p.pid, signal.SIGKILL); p.wait()
try: os.unlink(sock)
except OSError: pass
p, c = start()
time.sleep(3)
h = Conn(sock); h.call("set-client-info", name="iPhone", kind="ios", capabilities=digest_caps)
stale = h.call("list-workspaces", since=cursor, limit=80)
print("CAP have: the old cursor after the restart: bytes %d since_stale %s" % (h.last, stale.get("data", {}).get("since_stale")))
request = {"ids": [w["id"] for w in held], "digests": "".join(w.get("h", "") for w in held)}
request_bytes = len(json.dumps({"id": 1, "cmd": "list-workspaces", "limit": 80, "have": request}, separators=(",", ":")))
t = time.time(); got = h.call("list-workspaces", limit=80, have=request); reply_bytes = h.last; ms = (time.time() - t) * 1000
gd = got.get("data", {})
print("CAP have: ok %s request %d bytes, reply %d bytes in %.0f ms: changed %d renumbered %d removed %d order %s stale %s error %s" % (
    got.get("ok"), request_bytes, reply_bytes, ms, len(gd.get("changed") or []), len(gd.get("renumbered") or []), len(gd.get("removed") or []),
    len(gd.get("order") or []), gd.get("since_stale"), got.get("error")))
fresh, fresh_bytes, _ = pages(h)
print("CAP have: the same list read as pages after the restart: %d rows in %d bytes; have costs %.1f%% of it" % (
    len(fresh), fresh_bytes, 100.0 * (request_bytes + reply_bytes) / max(fresh_bytes, 1)))
if gd.get("changed"):
    was = {w["id"]: w for w in held}; row = gd["changed"][0]; old = was.get(row["id"], {})
    out = collections.Counter(); ex = {}
    if old: walk(old, row, "ws", [], out)
    print("CAP have: a changed row differs in", sorted((lvl, k) for (lvl, k, _) in out), {k: ex[k] for k in list(ex)[:6]})
# The rows the phone holds after the catch-up are the rows a fresh read gives.
def renumber(row, numbers):
    it = iter(numbers)
    def layout(node):
        if not isinstance(node, dict): return
        kind = node.get("type")
        if kind == "leaf" and isinstance(node.get("pane"), int): node["pane"] = next(it)
        elif kind == "split":
            if isinstance(node.get("split"), int): node["split"] = next(it)
            layout(node.get("a")); layout(node.get("b"))
        elif kind == "stack":
            node["panes"] = [next(it) if isinstance(x, int) else x for x in node.get("panes", [])]
            if isinstance(node.get("expanded"), int): node["expanded"] = next(it)
    for sc in row.get("screens", []):
        for k in ("id", "active_pane", "zoomed_pane"):
            if isinstance(sc.get(k), int) and not isinstance(sc.get(k), bool): sc[k] = next(it)
        layout(sc.get("layout"))
        for col in sc.get("columns", []):
            if isinstance(col.get("id"), int): col["id"] = next(it)
            layout(col.get("layout"))
            for r in col.get("rows", []):
                if isinstance(r.get("id"), int): r["id"] = next(it)
                layout(r.get("layout"))
        for pn in sc.get("panes", []):
            if isinstance(pn.get("id"), int): pn["id"] = next(it)
            for tb in pn.get("tabs", []):
                if isinstance(tb.get("surface"), int): tb["surface"] = next(it)
    return next(it, None) is None
if gd.get("delta"):
    now = {w["id"]: json.loads(json.dumps(w)) for w in held}
    for i in gd.get("removed", []): now.pop(i, None)
    for w in gd.get("changed", []): now[w["id"]] = w
    fits = all(renumber(now[e[0]], e[1:]) for e in gd.get("renumbered", []))
    ends = gd.get("renumbered_h", "")
    for n, e in enumerate(gd.get("renumbered", [])): now[e[0]]["h"] = now[e[0]]["h"][:12] + ends[n * 8:n * 8 + 8]
    same = sum(1 for w in fresh if w["id"] in now and now[w["id"]] == w)
    print("CAP have: after the catch-up the phone holds %d rows; equal to the fresh read's row %d of %d; numbers fit %s" % (len(now), same, len(fresh), fits))
os.kill(p.pid, signal.SIGKILL)
