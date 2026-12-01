# Heap-growth load for an acpmux daemon: reconnect+initialize, status polls, events pages.
# usage: load.py ACPMUX_BIN WORKDIR SECONDS [heap_rate]
import json, os, socket, subprocess, sys, threading, time
binp, work, secs = sys.argv[1], sys.argv[2], float(sys.argv[3])
rate = sys.argv[4] if len(sys.argv) > 4 else "0"
home = os.path.join(work, "home"); os.makedirs(os.path.join(home, "sessions"), mode=0o700, exist_ok=True)
os.chmod(work, 0o700); os.chmod(home, 0o700); os.chmod(os.path.join(home, "sessions"), 0o700)
ids = [f"01a15905-0000-7000-8000-{i:012d}" for i in range(40)]
for i, sid in enumerate(ids):
    d = os.path.join(home, "sessions", sid); os.makedirs(os.path.join(d, "events"), mode=0o700, exist_ok=True)
    os.chmod(d, 0o700); os.chmod(os.path.join(d, "events"), 0o700)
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
sock = os.path.join(work, "s.sock")
env = {"PATH": "/usr/bin:/bin", "HOME": work, "ACPMUX_HOME": home, "ACPMUX_SOCKET": sock, "ACPMUX_AGENT_LAUNCH": "deny",
       "ACPMUX_SESSION_CPU_CLASS": "normal", "ACPMUX_HEAP_SAMPLE_BYTES": rate, "TMPDIR": work}
d = subprocess.Popen([binp, "daemon", "run", "--ready-fd", "1", "--log", "warn"], env=env, stdout=subprocess.PIPE,
                     stderr=open(os.path.join(work, "daemon.err"), "w"), stdin=subprocess.DEVNULL)
for line in d.stdout:
    try:
        if json.loads(line).get("ready"): break
    except Exception: pass
pid = d.pid
open(os.path.join(work, "daemon.pid"), "w").write(str(pid))
calls = {"initialize": 0, "status": 0, "events": 0, "err": 0}
lock = threading.Lock()
class C:
    def __init__(s):
        s.s = socket.socket(socket.AF_UNIX); s.s.connect(sock); s.s.settimeout(30); s.f = s.s.makefile("rb"); s.n = 0
    def call(s, m, p):
        s.n += 1; s.s.sendall((json.dumps({"jsonrpc": "2.0", "id": s.n, "method": m, "params": p}) + "\n").encode())
        while True:
            l = s.f.readline()
            if not l: raise EOFError
            v = json.loads(l)
            if v.get("id") == s.n:
                with lock: calls[m.split("/")[-1]] = calls.get(m.split("/")[-1], 0) + 1
                if "error" in v:
                    with lock: calls["err"] += 1
                return v
    def close(s): s.s.close()
HELLO = {"protocolVersion": 1, "clientInfo": {"name": "pane", "version": "0"}}
stop = time.time() + secs
def reconnecter(k):
    i = 0
    while time.time() < stop:
        try:
            c = C(); c.call("initialize", HELLO)
            c.call("_acpmux/status", {})
            sid = ids[(i + k) % len(ids)]
            c.call("_acpmux/events", {"sessionId": sid, "afterSeq": (i * 13) % 150, "limit": 64})
            c.close()
        except Exception as e:
            with lock: calls["err"] += 1
        i += 1
def poller():
    c = C(); c.call("initialize", HELLO)
    while time.time() < stop:
        try: c.call("_acpmux/status", {}); time.sleep(0.2)
        except Exception: c = C(); c.call("initialize", HELLO)
def rss():
    for l in open(f"/proc/{pid}/status"):
        if l.startswith("VmRSS"): return int(l.split()[1]) // 1024
ths = [threading.Thread(target=reconnecter, args=(k,)) for k in range(6)] + [threading.Thread(target=poller) for _ in range(2)]
t0 = time.time(); [t.start() for t in ths]
samples = []
while time.time() < stop:
    time.sleep(10); samples.append((round(time.time() - t0), rss()))
    print("RSS", samples[-1], dict(calls), flush=True)
[t.join() for t in ths]
if rate != "0":
    out = subprocess.run([binp, "daemon", "heap-dump", "--json"], env=env, capture_output=True, text=True)
    open(os.path.join(work, "heap.json"), "w").write(out.stdout + out.stderr)
# growth/h from a fit over samples after the first minute
pts = [p for p in samples if p[0] >= 60] or samples
n = len(pts); mx = sum(p[0] for p in pts) / n; my = sum(p[1] for p in pts) / n
slope = sum((p[0] - mx) * (p[1] - my) for p in pts) / max(1e-9, sum((p[0] - mx) ** 2 for p in pts))
cpu = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
print("RESULT", json.dumps({"rss_start_mb": samples[0][1], "rss_end_mb": samples[-1][1], "growth_mb_per_h": round(slope * 3600, 1),
      "calls": calls, "secs": secs, "cpu_s": (int(cpu[11]) + int(cpu[12])) / os.sysconf("SC_CLK_TCK")}), flush=True)
d.terminate(); d.wait(10)
