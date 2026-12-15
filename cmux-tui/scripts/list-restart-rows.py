#!/usr/bin/env python3
"""After a kill -9 and restart of a headless cmux-tui daemon whose terminals run: how many
list-workspaces rows read differently right after the restart than later, by field.

usage: list-restart-rows.py BIN N [RUNNING [IN_GIT]]
  N workspaces, RUNNING of them with a started shell (default N/4), IN_GIT of those in a git
  checkout (default RUNNING/2). Two restarts: the daemon alone (its terminals' hosts live on and
  are adopted), then the daemon and every host (the terminals are started again)."""
import json, os, signal, socket, subprocess, sys, tempfile, time
BIN, N = sys.argv[1], int(sys.argv[2])
RUNNING = int(sys.argv[3]) if len(sys.argv) > 3 else N // 4
IN_GIT = int(sys.argv[4]) if len(sys.argv) > 4 else RUNNING // 2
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
            s.last = len(line) + 1
            m = json.loads(line)
            if m.get("id") == rid and "ok" in m: return m
home = tempfile.mkdtemp(prefix="lrrows", dir="/tmp")
sock, state = os.path.join(home, "s.sock"), os.path.join(home, "state")
repo = os.path.join(home, "checkout"); os.makedirs(repo)
genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid", GIT_COMMITTER_NAME="t",
            GIT_COMMITTER_EMAIL="t@example.invalid", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_SYSTEM="/dev/null")
subprocess.run(["git", "init", "-q", "-b", "feature/listed", repo], check=True, env=genv)
subprocess.run(["git", "-C", repo, "commit", "-q", "--allow-empty", "-m", "one"], check=True, env=genv)
env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home + "/.config", XDG_STATE_HOME=home + "/.local/state",
           XDG_DATA_HOME=home + "/.local/share", XDG_CACHE_HOME=home + "/.cache",
           SHELL=next(s for s in ("/bin/zsh", "/bin/bash", "/bin/sh") if os.path.exists(s)))
def start():
    p = subprocess.Popen([BIN, "--headless", "--session", "lrrows", "--socket", sock, "--state", state], env=env,
                         stdout=subprocess.DEVNULL, stderr=open(home + "/daemon.err", "ab"))
    DAEMONS.append(str(p.pid))
    for _ in range(600):
        try: return p, Conn(sock)
        except OSError: time.sleep(0.1)
    raise RuntimeError("no socket: " + open(home + "/daemon.err").read()[-2000:])
FIELDS = ("title", "cwd", "git_branch", "dead")
def rows(c):
    """Each workspace's tabs as the fields a slim row lists of them, by workspace key."""
    m = c.call("list-workspaces")
    if not m.get("ok"): raise RuntimeError(str(m)[:300])
    out = {}
    for w in m["data"]["workspaces"]:
        out[w.get("key")] = [tuple(t.get(f) for f in FIELDS) + (t.get("terminal_state"),)
                             for sc in w.get("screens", []) for pn in sc.get("panes", []) for t in pn.get("tabs", [])]
    return out
SLIM2 = ["list-workspaces-%s-v1" % n for n in ("known", "limit", "page", "omit-empty", "slim", "snapshot")] + ["list-workspaces-slim-v2"]
def slim_rows():
    """Every workspace row as a phone that reads the second slim row is sent it, by key, and the bytes."""
    k = Conn(sock); k.call("set-client-info", name="iPhone", kind="ios", capabilities=SLIM2)
    m = k.call("list-workspaces"); k.k.close()
    if not m.get("ok"): raise RuntimeError(str(m)[:300])
    return {w.get("key"): json.dumps(w, sort_keys=True) for w in m["data"]["workspaces"]}
def phone():
    """A phone that reads the second slim row, and the cursor of the list it read first."""
    k = Conn(sock); k.call("set-client-info", name="iPhone", kind="ios", capabilities=SLIM2)
    d = k.call("list-workspaces", limit=100000, snapshot=True)["data"]
    return k, {"epoch": d.get("epoch"), "seq": d.get("seq")}, k.last
def caught_up(k, cur):
    """What that phone is sent for everything since its first list: rows, bytes, the reply's keys."""
    m = k.call("list-workspaces", since=cur, limit=100000); d = m.get("data") or {}
    return len(d.get("changed") or d.get("workspaces") or []), k.last, d.get("since_stale"), len(d.get("removed") or [])
def slim_differ(a, b):
    return sum(1 for key, row in b.items() if a.get(key) != row), sum(len(row) for key, row in b.items() if a.get(key) != row)
def differ(a, b):
    """Rows of b that read differently than in a: (title or cwd or dead, git_branch alone)."""
    shown = branch = 0
    for key, tabs in b.items():
        was = a.get(key)
        if was is None or len(was) != len(tabs): shown += 1; continue
        if any(x[0] != y[0] or x[1] != y[1] or x[3] != y[3] for x, y in zip(was, tabs)): shown += 1
        elif any(x[2] != y[2] for x, y in zip(was, tabs)): branch += 1
    return shown, branch
DAEMONS = []
def hosts():
    """The terminal hosts of this run: `__terminal-host` processes whose `--owner` ends in
    `@<pid>` of a daemon this script started, wherever their parent went."""
    out = subprocess.run(["ps", "-eo", "pid=,args="], capture_output=True, text=True).stdout
    found = []
    for l in out.splitlines():
        pid, _, args = l.strip().partition(" ")
        if "__terminal-host" not in args or "--owner" not in args: continue
        owner = args.split("--owner", 1)[1].split()[0].lstrip("=")
        if owner.rsplit("@", 1)[-1] in DAEMONS: found.append(int(pid))
    return found
def sample(a, b):
    """One row of b that reads differently than in a, as (before, after) tab fields."""
    for key, tabs in b.items():
        if a.get(key) != tabs: return "%s -> %s" % (a.get(key), tabs)
    return "none"
p, c = start()
for i in range(N):
    m = c.call("new-workspace", name=f"w{i}", cols=80, rows=24)
    if not m.get("ok"): raise RuntimeError("new-workspace: " + str(m)[:300])
started = 0
tree = c.call("list-workspaces")["data"]["workspaces"]
named = {w["name"]: w for w in tree}
for i in range(RUNNING):
    tab = named[f"w{i}"]["screens"][0]["panes"][0]["tabs"][0]
    if c.call("read-screen", surface=tab["surface"]).get("ok"): started += 1
    if i < IN_GIT: c.call("send", surface=tab["surface"], text=f"cd {repo}\n")
deadline = time.time() + 120
while True:
    before = rows(c)
    running = sum(1 for tabs in before.values() if any(t[4] == "running" and t[0] for t in tabs))
    in_git = sum(1 for tabs in before.values() if any(t[2] for t in tabs))
    if (running >= RUNNING and in_git >= IN_GIT) or time.time() > deadline: break
    time.sleep(0.5)
time.sleep(3); before = rows(c)
print("ROWS made %d workspaces; shells started %d; rows with a running titled terminal %d; rows with a git branch %d" % (len(before), started, running, in_git))
def restart(what, kill_hosts):
    global p, c
    pids = hosts() if kill_hosts else []
    held = rows(c); held2 = slim_rows()
    os.kill(p.pid, signal.SIGKILL); p.wait(); c.k.close()
    for pid in pids:
        try: os.kill(pid, signal.SIGKILL)
        except OSError: pass
    try: os.unlink(sock)
    except OSError: pass
    t0 = time.time(); p, c = start()
    first = rows(c); t_first = time.time() - t0
    first2 = slim_rows(); ph, cur, first_bytes = phone()
    s, b = differ(held, first)
    states = {}
    for tabs in first.values():
        for t in tabs: states[t[4]] = states.get(t[4], 0) + 1
    print("ROWS %s: first list +%.2f s: %d rows; against the rows before the kill: title/cwd/dead differ in %d, git branch alone in %d; terminal states %s%s" % (
        what, t_first, len(first), s, b, states, ("; hosts killed %d" % len(pids)) if kill_hosts else ""))
    print("ROWS %s: a row that differs in the first list (title, cwd, git_branch, dead, state): %s" % (what, sample(held, first)[:400]))
    last_shown = last_branch = None; prev = first; changes = 0; polls = []
    flips = {}; shows = {}
    while time.time() - t0 < 20:
        time.sleep(0.25)
        now = rows(c); at = time.time() - t0
        s, b = differ(held, now)
        ds, db = differ(prev, now)
        if ds or db: changes += ds + db; polls.append("+%.1fs %d/%d" % (at, ds, db))
        for key, tabs in now.items():
            for x, y in zip(prev.get(key) or [], tabs):
                for i, f in enumerate(FIELDS + ("terminal_state",)):
                    if x[i] != y[i]: flips[f] = flips.get(f, 0) + 1; shows.setdefault(f, "%r -> %r" % (x[i], y[i]))
        if s: last_shown = at
        if b: last_branch = at
        prev = now
    s10, b10 = differ(first, prev)
    last2 = slim_rows()
    print("ROWS %s: a slim-v2 phone's catch-up 20 s after its first list (first page %d bytes, cursor %s): %d rows changed, %d bytes, since_stale %s, removed %d" % ((what, first_bytes, cur) + caught_up(ph, cur)))
    ph.k.close()
    print("ROWS %s: slim-v2 rows (whole row as sent): first list against before the kill %d rows (%d bytes); 20 s later against the first list %d rows (%d bytes); 20 s later against before the kill %d rows" % (
        (what,) + slim_differ(held2, first2) + slim_differ(first2, last2) + (slim_differ(held2, last2)[0],)))
    for key, row in last2.items():
        if first2.get(key) != row: print("ROWS %s: a slim-v2 row first/later: %s -> %s" % (what, (first2.get(key) or "")[:500], row[:500])); break
    sb, bb = differ(held, prev)
    print("ROWS %s: rows that read differently in the first list than 20 s later: title/cwd/dead %d, git branch alone %d (of %d)" % (what, s10, b10, len(prev)))
    print("ROWS %s: tab fields that changed between polls (count, first seen): %s" % (what, "; ".join("%s x%d %s" % (f, n, shows[f][:120]) for f, n in sorted(flips.items())) or "none"))
    print("ROWS %s: row changes seen between polls (title-cwd-dead/branch): %s" % (what, ", ".join(polls) or "none"))
    states = {}
    for tabs in prev.values():
        for t in tabs: states[t[4]] = states.get(t[4], 0) + 1
    print("ROWS %s: terminal states 20 s later %s; hosts alive %d; a row that still differs from before the kill: %s" % (what, states, len(hosts()), sample(held, prev)[:400]))
    print("ROWS %s: last poll that differed from before the kill: title/cwd/dead %s, git branch %s; 20 s later against before the kill: %d, %d" % (
        what, "never" if last_shown is None else "+%.1f s" % last_shown, "never" if last_branch is None else "+%.1f s" % last_branch, sb, bb))
restart("daemon killed, hosts alive (adopted)", False)
time.sleep(2)
restart("daemon and hosts killed (started again)", True)
os.kill(p.pid, signal.SIGKILL)
for pid in hosts():
    try: os.kill(pid, signal.SIGKILL)
    except OSError: pass
