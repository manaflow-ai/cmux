"""cu-two-cursors, inside the guest (guest.sh runs it in the console user's session).

Two agent sessions drive the Rust Computer Use engine (cmux-rd __computer-use-worker, built from the
run's engine ref) at once, each in its own window, side by side: the overlay draws one cursor per
session, colored by cursor::session_color (FNV-1a of the session key). agent-a hashes to cmux blue,
agent-o to orange. Each agent clicks at several spots in its window and on its Done button; midway,
agent-o tries a click in agent-a's window and the lease refuses it (window_leased). The screen is
recorded with screencapture -v, and stills are taken while both agents act.

  python3 -I ctc.py DIR       (DIR holds ctcprobe, cpsprobe and cmux-rd; writes DIR/out)

Writes out/results.jsonl (one line per call), out/ctc.txt (the CTC summary lines), out/ctc.mov and
out/both-*.png. Python 3.9 (the image's Command Line Tools).
"""
from __future__ import annotations

import json
import os
import random
import signal
import socket
import subprocess
import sys
import threading
import time
import uuid

D = sys.argv[1]
OUT = os.path.join(D, "out")
os.makedirs(OUT, exist_ok=True)
TARGET = os.path.join(D, "ctcprobe")
HELPER = os.path.join(D, "cpsprobe")  # screen, park, allow-capture (cu-pointer-stays/cpsprobe.m)
RD = os.path.join(D, "cmux-rd")
LOG = os.path.join(OUT, "target.log")
RESULTS = os.path.join(OUT, "results.jsonl")
VIDEO_S = 45
AGENT_S = 20
# (session key, label on the cursor, window title, column). Keys picked by their session_color:
# FNV-1a("agent-a") % 8 = 0 (cmux blue), FNV-1a("agent-o") % 8 = 2 (orange).
AGENTS = [("agent-a", "Agent A", "Agent A window", 0), ("agent-o", "Agent O", "Agent O window", 1)]
T0 = time.time()
_lock = threading.Lock()


def note(**kw):
    kw.setdefault("t", round(time.time() - T0, 3))
    with _lock, open(RESULTS, "a") as f:
        f.write(json.dumps(kw) + "\n")


def helper(*args, timeout=30):
    p = subprocess.run([HELPER] + [str(a) for a in args], capture_output=True, text=True, timeout=timeout)
    try:
        return json.loads(p.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        return {"error": "cpsprobe %s: rc %s %s" % (args[0], p.returncode, p.stderr.strip()[:200])}


def allow_capture_prompt(wait_s=15):
    """A 4 s warm-up capture; presses the picker-bypass alert's Allow if it shows (as cps.py does)."""
    warm = os.path.join(D, "warm.mov")
    cap = subprocess.Popen(["screencapture", "-v", "-x", "-V", "4", warm],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    seen = {"pressed": False}
    t0 = time.time()
    while time.time() - t0 < wait_s:
        try:
            seen = json.loads(subprocess.run([HELPER, "allow-capture"], capture_output=True, text=True,
                                             timeout=20).stdout.strip() or "{}") or seen
        except (subprocess.TimeoutExpired, ValueError) as e:
            seen = {"pressed": False, "error": str(e)[:200]}
        if seen.get("pressed"):
            break
        time.sleep(0.5)
    try:
        cap.wait(timeout=30)
    except subprocess.TimeoutExpired:
        cap.kill()
    return seen


class Worker:
    """The engine process: one per run, shared by both agents (as NIGHTLY's daemon shares it)."""

    def __init__(self):
        sock_dir = os.path.join(D, "sock")
        os.makedirs(sock_dir, mode=0o700, exist_ok=True)
        os.chmod(sock_dir, 0o700)
        self.socket = os.path.join(sock_dir, "cu.sock")
        self.secret = os.urandom(32).hex()
        self.proc = subprocess.Popen([RD, "__computer-use-worker"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=open(os.path.join(OUT, "worker.err"), "w"), text=True, bufsize=1)
        self.control = []
        config = {"mode": "fullAccess", "allowForeground": True, "showCursor": True, "pauseOnTakeover": False,
                  "settle": "openai"}
        self.proc.stdin.write(json.dumps({"type": "configure", "config": config, "socket": self.socket,
                                          "secret": self.secret, "state_dir": os.path.join(D, "state"),
                                          "machine": "ctc"}) + "\n")
        self.proc.stdin.flush()
        self.ready = threading.Event()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            self.control.append(msg)
            if msg.get("type") in ("ready", "unavailable", "error"):
                self.ready.set()
            if msg.get("type") == "ask":
                self.proc.stdin.write(json.dumps({"type": "answer", "id": msg.get("id"), "answer": "allow_session"}) + "\n")
                self.proc.stdin.flush()
        self.ready.set()

    def stop(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=15)
        except Exception:
            self.proc.kill()


class Agent:
    """One agent session on its own socket connection, as two agents' bridges would be."""

    def __init__(self, worker, session, label):
        self.session, self.label = session, label
        self.conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.conn.settimeout(120)
        self.conn.connect(worker.socket)
        self.buf = b""
        self.next_id = 0
        self.conn.sendall((json.dumps({"secret": worker.secret}) + "\n").encode())
        self.hello = self._line()

    def _line(self):
        while b"\n" not in self.buf:
            chunk = self.conn.recv(1 << 20)
            if not chunk:
                raise IOError("the worker closed the socket")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)

    def call(self, name, arguments):
        self.next_id += 1
        rid = self.next_id
        t = time.time()
        self.conn.sendall((json.dumps({"id": rid, "method": "tools/call", "name": name, "arguments": arguments,
                                       "session": self.session, "label": self.label,
                                       "call_id": str(uuid.uuid4())}) + "\n").encode())
        while True:
            msg = self._line()
            if msg.get("id") == rid:
                r = msg.get("result") or {}
                body = r.get("body")
                note(phase="call", session=self.session, tool=name,
                     args=arguments,
                     call_s=round(time.time() - t, 3), ok=msg.get("ok"), is_error=r.get("is_error"),
                     error=msg.get("error"), body=json.dumps(body)[:800] if body is not None else None)
                return msg


def body_of(resp):
    r = resp.get("result") or {}
    return r.get("body"), r.get("is_error")


def find_window(body, title):
    windows = body.get("windows") if isinstance(body, dict) else body
    for w in windows or []:
        if isinstance(w, dict) and w.get("title") == title:
            return w
    return None


def leased_code(resp):
    """The refusal's code, wherever this engine puts it (result body or error)."""
    text = json.dumps(resp)
    return "window_leased" if "window_leased" in text else None


def windows():
    """The on-screen windows, front to back (ctcprobe windows)."""
    p = subprocess.run([TARGET, "windows"], capture_output=True, text=True, timeout=30)
    rows = []
    for line in p.stdout.splitlines():
        try:
            rows.append(json.loads(line))
        except ValueError:
            pass
    return rows


def main():
    lines = []
    targets = []
    screen = helper("screen")
    note(phase="setup", what="screen", screen=screen)
    print("CTC-SETUP screen %s" % json.dumps(screen), flush=True)
    # Two windows side by side, clear of the menu bar and the Dock, whatever the guest's display.
    sw, sh = float(screen.get("w") or 1024), float(screen.get("h") or 768)
    gap, top, bottom = 16.0, 64.0, 100.0
    cw, ch = (sw - 3 * gap) / 2, sh - top - bottom
    for session, _, title, col in AGENTS:
        x = gap + col * (cw + gap)
        targets.append(subprocess.Popen([TARGET, "target", title, str(x), str(top), str(cw), str(ch), LOG],
                                        stdout=subprocess.DEVNULL,
                                        stderr=open(os.path.join(OUT, "target-%s.err" % session), "w")))
        for _ in range(100):
            if os.path.exists(LOG) and ("%s ready" % title) in open(LOG).read():
                break
            time.sleep(0.1)
    note(phase="setup", what="targets", log=open(LOG).read() if os.path.exists(LOG) else "", content=[cw, ch])
    # The person's pointer, out of the way in the gap between the two windows. Never over the Dock:
    # hovering it makes the Dock's window cover the whole screen at layer 20, and the overlay then
    # counts every agent cursor as covered and hides it (the first runs: no cursor drawn at all).
    helper("park", sw / 2, top + ch / 2)

    worker = Worker()
    worker.ready.wait(90)
    note(phase="setup", what="worker", control=worker.control[:3])
    if not any(m.get("type") == "ready" for m in worker.control):
        note(phase="setup", what="blocked", reason="the engine never said ready")
        return 4
    agents = [Agent(worker, s, label) for s, label, _, _ in AGENTS]
    note(phase="setup", what="hello", hello=[a.hello for a in agents])

    listed, _ = body_of(agents[0].call("list_windows", {}))
    wins = {}
    for (session, _, title, _), agent in zip(AGENTS, agents):
        w = find_window(listed, title) or {"window_id": title}
        wins[session] = w
    note(phase="setup", what="windows", windows=wins)
    if not all(find_window(listed, t) for _, _, t, _ in AGENTS):
        note(phase="setup", what="list_windows raw", raw=str(listed)[:3000])

    def wid(session):
        w = wins[session]
        return str(w.get("window_id") or w.get("id"))

    # Pixel scale of each window's screenshot (click x/y are screenshot pixels).
    scale = {}
    for (session, _, _, _), agent in zip(AGENTS, agents):
        shot = agent.call("screenshot", {"window_id": wid(session), "force": True})
        png = (shot.get("result") or {}).get("png")
        frame = wins[session].get("frame") or {}
        fw = float(frame.get("width") or frame.get("w") or 820)
        fh = float(frame.get("height") or frame.get("h") or ch + 28)
        sx = 1.0
        if png:
            import base64
            import struct
            raw = base64.b64decode(png)
            if raw[:8] == b"\x89PNG\r\n\x1a\n":
                sx = struct.unpack(">II", raw[16:24])[0] / fw
        scale[session] = (fw, fh, sx)
    note(phase="setup", what="scale", scale=scale)

    allowed = allow_capture_prompt()
    print("CTC-SETUP capture prompt %s" % json.dumps(allowed), flush=True)
    note(phase="capture-prompt", **allowed)

    video = os.path.join(OUT, "ctc.mov")
    rec = subprocess.Popen(["screencapture", "-v", "-C", "-k", "-x", "-V", str(VIDEO_S), video],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           stderr=open(os.path.join(OUT, "screencapture.err"), "w"))
    video_t0 = time.time()
    note(phase="video-start")
    time.sleep(2.5)

    acted = {s: 0 for s, _, _, _ in AGENTS}
    lease = {}
    stop = threading.Event()

    def drive(idx):
        session, label, title, _ = AGENTS[idx]
        agent = agents[idx]
        fw, fh, sx = scale[session]
        rng = random.Random(idx + 7)
        t_end = time.time() + AGENT_S
        n = 0
        # Offset the two agents' rhythms so their glides overlap rather than alternate.
        time.sleep(0.4 * idx)
        while time.time() < t_end and not stop.is_set():
            n += 1
            if n % 5 == 0:
                # The window's Done button (content top-right; the title bar is fh - ch).
                resp = agent.call("click", {"window_id": wid(session), "x": round((fw - 100) * sx, 1),
                                            "y": round((fh - ch + 34) * sx, 1)})
            else:
                fx, fy = rng.uniform(0.12, 0.88), rng.uniform(0.25, 0.9)
                resp = agent.call("click", {"window_id": wid(session), "x": round(fw * fx * sx, 1),
                                            "y": round(fh * fy * sx, 1)})
            if resp.get("ok") is not False and not body_of(resp)[1]:
                acted[session] += 1
            if idx == 1 and n == 6 and not lease:
                # Agent O reaches into Agent A's window: the lease refuses it.
                other = AGENTS[0][0]
                fw0, fh0, sx0 = scale[other]
                r = agent.call("click", {"window_id": wid(other), "x": round(fw0 * 0.5 * sx0, 1),
                                         "y": round(fh0 * 0.5 * sx0, 1)})
                lease.update(code=leased_code(r), resp=json.dumps(r)[:1500], t_video=round(time.time() - video_t0, 2))
                print("CTC lease agent-o->agent-a code=%s" % lease["code"], flush=True)
            time.sleep(0.35)

    def stills():
        # Stills while both agents act (screencapture -C draws the system pointer; the agent cursors
        # are the overlay's windows, which any capture includes).
        for i, at in enumerate((6.0, 11.0, 16.0)):
            delay = video_t0 + 2.5 + at - time.time()
            if delay > 0:
                time.sleep(delay)
            path = os.path.join(OUT, "both-%d.png" % (i + 1))
            subprocess.run(["screencapture", "-C", "-x", path], timeout=30)
            # The worker's own windows are the cursor panels: where they are and whether they show.
            shown = windows()
            with open(os.path.join(OUT, "windows-%d.jsonl" % (i + 1)), "w") as f:
                f.write("".join(json.dumps(w) + "\n" for w in shown))
            panels = [w for w in shown if w.get("pid") == worker.proc.pid]
            note(phase="still", path=path, t_video=round(time.time() - video_t0, 2), panels=panels)
            print("CTC-SETUP still %d panels %s" % (i + 1, json.dumps(panels)), flush=True)

    threads = [threading.Thread(target=drive, args=(i,)) for i in range(len(AGENTS))] + [threading.Thread(target=stills)]
    for th in threads:
        th.start()
    for th in threads:
        th.join(timeout=AGENT_S + 120)
    stop.set()
    try:
        rec.wait(timeout=VIDEO_S + 30)
    except subprocess.TimeoutExpired:
        rec.send_signal(signal.SIGINT)
        try:
            rec.wait(timeout=30)
        except subprocess.TimeoutExpired:
            rec.kill()
    vbytes = os.path.getsize(video) if os.path.exists(video) else 0
    note(phase="video", bytes=vbytes, rc=rec.returncode)
    status = agents[0].call("status", {})
    with open(os.path.join(OUT, "status.json"), "w") as f:
        json.dump(status, f)
    events = open(LOG).read().splitlines() if os.path.exists(LOG) else []
    for session, _, title, _ in AGENTS:
        downs = sum(1 for e in events if (" %s down " % title) in e)
        line = "CTC %s acted=%d downs=%d" % (session, acted[session], downs)
        lines.append(line)
        print(line, flush=True)
    lines.append("CTC lease code=%s at_video_s=%s" % (lease.get("code"), lease.get("t_video")))
    lines.append("CTC video bytes=%d" % vbytes)
    note(phase="lease", **lease)
    with open(os.path.join(OUT, "ctc.txt"), "w") as f:
        f.write("\n".join(lines) + "\n")
    for a in agents:
        try:
            a.conn.close()
        except OSError:
            pass
    worker.stop()
    for t in targets:
        t.terminate()
    ok = all(acted[s] >= 3 for s, _, _, _ in AGENTS) and lease.get("code") == "window_leased" and vbytes > 0
    return 0 if ok else 1


if __name__ == "__main__":
    try:
        rc = main()
    except Exception as e:
        import traceback
        note(phase="crash", error=repr(e), tb=traceback.format_exc())
        rc = 4
    sys.exit(rc)
