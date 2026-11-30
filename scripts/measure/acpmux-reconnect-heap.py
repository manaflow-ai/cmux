# Heap-growth load for an acpmux daemon, by dimension (cmux-session-cost-constant p7d).
# usage: acpmux-reconnect-heap.py ACPMUX_BIN FAKE_AGENT WORKDIR SECONDS HEAP_RATE DIMS
# DIMS: comma list of
#   base  6 reconnecters (connect, initialize, status, an events page, close) and 2 status pollers
#   live  25 chats with live turns (fake agent "ticking"), so their logs keep growing
#   tail  events pages with afterSeq near the live chats' tails (needs live)
#   peer  2 peer daemons dialing this one, each reading the live chats in a loop (attach, peer_snapshot)
#   slow  4 clients attached to live chats with eventStream that never read their socket
# Prints RSS lines, a RESULT line (RSS growth MB/h by a fit after the first minute) and the
# daemon's sampled heap profile text (HEAP lines).
import json, os, socket, subprocess, sys, threading, time
binp, fake, work, secs, rate, dims = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), sys.argv[5], set(sys.argv[6].split(","))
LIVE = 25


def private(p):
    os.makedirs(p, mode=0o700, exist_ok=True); os.chmod(p, 0o700)


def fixture(home):
    private(home); private(os.path.join(home, "sessions"))
    ids = [f"01a15905-0000-7000-8000-{i:012d}" for i in range(40)]
    for i, sid in enumerate(ids):
        d = os.path.join(home, "sessions", sid); private(d); private(os.path.join(d, "events"))
        n = 200
        meta = {"schema": "acpmux.session.v1", "id": sid, "name": f"chat-{i}", "harness": "claude", "harnessArgv": ["claude"],
                "cwd": "/tmp", "agentSessionId": f"agent-{sid}", "status": "idle" if i % 2 else "closed",
                "createdAt": 1791000000000, "updatedAt": 1791000005000, "lastSeq": n, "eventCount": n, "turnCount": 1,
                "title": "t", "lastPrompt": "x" * 200, "preview": "y" * 600}
        with open(os.path.join(d, "session.json"), "w") as f: json.dump(meta, f)
        with open(os.path.join(d, "events", "000001.ndjson"), "w") as f:
            for s in range(1, n + 1):
                f.write(json.dumps({"seq": s, "at": 1791000000000 + s, "dir": "in", "kind": "agent_message_chunk",
                    "msg": {"method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"chunk {s} " + "z" * 300}}}}}) + "\n")
        for p in (os.path.join(d, "session.json"), os.path.join(d, "events", "000001.ndjson")): os.chmod(p, 0o600)
    with open(os.path.join(home, "config.json"), "w") as f:
        json.dump({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake",
                   "permissionPolicy": "approve-all"}, f)
    os.chmod(os.path.join(home, "config.json"), 0o600)
    return ids


def start(tag, listen, heap):
    root = os.path.join(work, tag); private(root)
    home = os.path.join(root, "home")
    ids = fixture(home) if tag == "main" else (private(home), private(os.path.join(home, "sessions")))[0] or []
    sock = os.path.join(root, "s.sock")
    env = {"PATH": "/usr/bin:/bin", "HOME": root, "ACPMUX_HOME": home, "ACPMUX_SOCKET": sock, "ACPMUX_AGENT_HOSTS": "0",
           "ACPMUX_CATALOG_FETCH": "0", "ACPMUX_LOGIN_ENV": "0", "ACPMUX_SPARE_HARNESS": "0",
           "ACPMUX_SESSION_CPU_CLASS": "normal", "TMPDIR": root}
    if heap != "0": env["ACPMUX_HEAP_SAMPLE_BYTES"] = heap
    argv = [binp, "daemon", "run", "--ready-fd", "1", "--log", "warn"] + (["--listen", "127.0.0.1:0"] if listen else [])
    d = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=open(os.path.join(root, "daemon.err"), "w"), stdin=subprocess.DEVNULL)
    addr = None
    for line in d.stdout:
        try:
            v = json.loads(line)
            if v.get("ready"): addr = v.get("listen"); break
        except Exception: pass
    return {"proc": d, "env": env, "sock": sock, "home": home, "listen": addr, "ids": ids}


calls = {"err": 0}
errs = {}
lock = threading.Lock()


def count(k, err=None):
    with lock:
        calls[k] = calls.get(k, 0) + 1
        if err is not None:
            calls["err"] += 1; errs[k] = str(err)[:300]


class C:
    def __init__(s, sock):
        s.s = socket.socket(socket.AF_UNIX); s.s.connect(sock); s.s.settimeout(120); s.f = s.s.makefile("rb"); s.n = 0

    def send(s, m, p):
        s.n += 1; s.s.sendall((json.dumps({"jsonrpc": "2.0", "id": s.n, "method": m, "params": p}) + "\n").encode())

    def call(s, m, p):
        s.send(m, p)
        while True:
            l = s.f.readline()
            if not l: raise EOFError(m)
            v = json.loads(l)
            if v.get("id") == s.n and "method" not in v:
                count(m.split("/")[-1], v.get("error"))
                return v

    def close(s): s.s.close()


HELLO = {"protocolVersion": 1, "clientInfo": {"name": "pane", "version": "0"}}
main = start("main", "peer" in dims, rate)
pid = main["proc"].pid
stop = time.time() + secs
live_ids, tails = [], {}


def text(t): return [{"type": "text", "text": t}]


def live_turns(sid):
    # One connection per chat, a turn always running: ~5 records/s per chat.
    c = C(main["sock"]); c.call("initialize", HELLO)
    while time.time() < stop:
        try:
            c.call("session/prompt", {"sessionId": sid, "prompt": text("ticking:600:200")})
        except Exception as e:
            count("prompt", e); time.sleep(1)
            try: c = C(main["sock"]); c.call("initialize", HELLO)
            except Exception: pass


if "live" in dims:
    c = C(main["sock"]); c.call("initialize", HELLO)
    for i in range(LIVE):
        r = c.call("session/new", {"cwd": work, "mcpServers": []})
        if "result" in r: live_ids.append(r["result"]["sessionId"])
    c.close()
    print("LIVE", len(live_ids), errs, flush=True)


def reconnecter(k):
    i = 0
    pool = main["ids"]
    while time.time() < stop:
        try:
            c = C(main["sock"]); c.call("initialize", HELLO)
            c.call("_acpmux/status", {})
            if "tail" in dims and live_ids and i % 2:
                sid = live_ids[(i + k) % len(live_ids)]
                after = max(0, tails.get(sid, 0) - 40)
                r = c.call("_acpmux/events", {"sessionId": sid, "afterSeq": after, "limit": 64})
                ev = (r.get("result") or {}).get("events") or []
                if ev: tails[sid] = max(tails.get(sid, 0), ev[-1].get("seq", 0))
            else:
                c.call("_acpmux/events", {"sessionId": pool[(i + k) % len(pool)], "afterSeq": (i * 13) % 150, "limit": 64})
            c.close()
        except Exception as e:
            count("reconnect", e)
        i += 1


def poller():
    c = C(main["sock"]); c.call("initialize", HELLO)
    while time.time() < stop:
        try: c.call("_acpmux/status", {}); time.sleep(0.2)
        except Exception as e:
            count("poll", e)
            try: c = C(main["sock"]); c.call("initialize", HELLO)
            except Exception: time.sleep(1)


peers = []


def peer_reader(p, name):
    c = C(p["sock"]); c.call("initialize", HELLO)
    i = 0
    while time.time() < stop:
        sid = f"{name}/{live_ids[i % len(live_ids)]}"
        try:
            c.call("_acpmux/attach", {"sessionId": sid, "visible": False, "kinds": ["transcript"], "limit": 400, "maxBytes": 4 << 20})
            c.call("_acpmux/peer_snapshot", {"sessionId": sid, "limit": 400, "maxBytes": 4 << 20})
            c.call("_acpmux/status", {})
            time.sleep(0.1)
        except Exception as e:
            count("peer", e); time.sleep(1)
            try: c = C(p["sock"]); c.call("initialize", HELLO)
            except Exception: pass
        i += 1


if "peer" in dims and live_ids:
    token = json.load(open(os.path.join(main["home"], "config.json")))["websocket"]["token"]
    peer_token = open(os.path.join(main["home"], "run", "peer.token")).read()
    for k in range(2):
        p = start(f"peer{k}", False, "0")
        c = C(p["sock"]); c.call("initialize", HELLO)
        r = c.call("_acpmux/peer_add", {"name": "mainhost", "url": f"ws://{main['listen']}", "token": token,
                                         "peerToken": peer_token, "wait": True})
        print("PEER", k, json.dumps(r)[:300], flush=True)
        c.close(); peers.append(p)

slow = []
if "slow" in dims and live_ids:
    for k in range(4):
        c = C(main["sock"]); c.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        c.call("initialize", HELLO)
        for sid in live_ids:
            c.call("_acpmux/attach", {"sessionId": sid, "visible": True, "eventStream": True, "limit": 400, "maxBytes": 128 << 10})
        slow.append(c)  # never read again


def rss():
    for l in open(f"/proc/{pid}/status"):
        if l.startswith("VmRSS"): return int(l.split()[1]) // 1024


ths = [threading.Thread(target=live_turns, args=(sid,), daemon=True) for sid in live_ids]
if "base" in dims or "tail" in dims:
    ths += [threading.Thread(target=reconnecter, args=(k,)) for k in range(6)] + [threading.Thread(target=poller) for _ in range(2)]
ths += [threading.Thread(target=peer_reader, args=(p, "mainhost")) for p in peers]
t0 = time.time(); [t.start() for t in ths]
samples = []
while time.time() < stop:
    time.sleep(10); samples.append((round(time.time() - t0), rss()))
    print("RSS", samples[-1], dict(calls), flush=True)
for t in ths:
    if not t.daemon: t.join(30)
if rate != "0":
    out = subprocess.run([binp, "daemon", "heap-dump", "--top", "20"], env=main["env"], capture_output=True, text=True, timeout=120)
    open(os.path.join(work, "heap.txt"), "w").write(out.stdout + out.stderr)
    for l in (out.stdout + out.stderr).splitlines(): print("HEAP", l, flush=True)
pts = [p for p in samples if p[0] >= 60] or samples
n = len(pts); mx = sum(p[0] for p in pts) / n; my = sum(p[1] for p in pts) / n
slope = sum((p[0] - mx) * (p[1] - my) for p in pts) / max(1e-9, sum((p[0] - mx) ** 2 for p in pts))
cpu = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
print("RESULT", json.dumps({"dims": sorted(dims), "rss_start_mb": samples[0][1], "rss_end_mb": samples[-1][1],
      "growth_mb_per_h": round(slope * 3600, 1), "calls": calls, "errors": errs, "secs": secs,
      "cpu_s": (int(cpu[11]) + int(cpu[12])) / os.sysconf("SC_CLK_TCK")}), flush=True)
for c in slow: c.close()
for p in [main] + peers:
    p["proc"].terminate()
    try: p["proc"].wait(15)
    except Exception: p["proc"].kill()
