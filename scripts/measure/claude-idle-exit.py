#!/usr/bin/env python3
"""Idle Claude chats: resident vs exited (acpmux's idle exit, hub/idle.rs), measured with the real claude binary.

Each chat is `claude -p --input-format stream-json` (how acpmux runs Claude) against a local stub of the Messages
API that answers every turn with "ok" at once: no credential, no inference, so a turn's time is Claude Code's own.

  resident  N idle chats keep their claude process after a turn (no idle exit)
  exited    the N idle chats' processes have ended, as the idle exit leaves them (their transcripts stay)

For each, the RSS of the idle chats and one live chat's turn time (send to `result`, p50/p95) while they sit there,
then the wake: an exited chat's next message through `claude --resume` (spawn to `result`) against a resident
chat's next turn.

  python3 scripts/measure/claude-idle-exit.py [--idle 100] [--turns 30] [--wakes 10] [--claude PATH] [--json]

CLAUDE_CONFIG_DIR is a fresh folder, so the host's settings, hooks and MCP servers are not read (`--user-config`
keeps them).
"""
import argparse
import http.server
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid


def sse(events):
    return "".join(f"event: {name}\ndata: {json.dumps(body)}\n\n" for name, body in events).encode()


def answer(model):
    usage = {"input_tokens": 10, "output_tokens": 1, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
    return sse([
        ("message_start", {"type": "message_start", "message": {
            "id": "msg_" + uuid.uuid4().hex, "type": "message", "role": "assistant", "model": model,
            "content": [], "stop_reason": None, "stop_sequence": None, "usage": usage}}),
        ("content_block_start", {"type": "content_block_start", "index": 0,
                                 "content_block": {"type": "text", "text": ""}}),
        ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                 "delta": {"type": "text_delta", "text": "ok"}}),
        ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                           "usage": {"output_tokens": 1}}),
        ("message_stop", {"type": "message_stop"}),
    ])


class Stub(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body, kind="application/json"):
        self.send_response(code)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(200, b'{"data":[],"has_more":false}')

    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        if self.path.startswith("/v1/messages/count_tokens"):
            return self.reply(200, b'{"input_tokens":10}')
        if self.path.startswith("/v1/messages"):
            if body.get("stream"):
                return self.reply(200, answer(body.get("model", "m")), "text/event-stream")
            usage = {"input_tokens": 10, "output_tokens": 1}
            msg = {"id": "msg_x", "type": "message", "role": "assistant", "model": body.get("model", "m"),
                   "content": [{"type": "text", "text": "ok"}], "stop_reason": "end_turn", "usage": usage}
            return self.reply(200, json.dumps(msg).encode())
        self.reply(404, b"{}")


class Chat:
    def __init__(self, claude, env, cwd, sid, resume=False):
        args = [claude, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--model", "claude-sonnet-4-5", "--permission-mode", "bypassPermissions"]
        args += ["--resume", sid] if resume else ["--session-id", sid]
        self.sid = sid
        self.p = subprocess.Popen(args, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1)

    def turn(self, text="hi"):
        """send one message; seconds until its `result`"""
        t = time.monotonic()
        msg = {"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": text}]}}
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()
        for line in self.p.stdout:
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            if ev.get("type") == "result":
                if ev.get("is_error"):
                    raise RuntimeError("turn failed: %s" % line[:300])
                return time.monotonic() - t
        raise RuntimeError("claude ended before its result (exit %s)" % self.p.wait())

    def close(self):
        try:
            self.p.stdin.close()
        except OSError:
            pass
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()


def rss_mb(pids):
    """RSS of pids and everything under them, MB"""
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,rss="], capture_output=True, text=True).stdout
    rows = [tuple(int(x) for x in l.split()) for l in out.splitlines() if l.strip()]
    kids = {}
    for pid, ppid, _ in rows:
        kids.setdefault(ppid, []).append(pid)
    rss = {pid: r for pid, _, r in rows}
    seen, todo = set(), list(pids)
    while todo:
        p = todo.pop()
        if p in seen or p not in rss:
            continue
        seen.add(p)
        todo += kids.get(p, [])
    return sum(rss[p] for p in seen) / 1024


def pct(v, p):
    v = sorted(v)
    return v[min(len(v) - 1, int(round(p * (len(v) - 1))))] * 1000


def live_turns(live, n):
    return [live.turn("again") for _ in range(n)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--idle", type=int, default=100)
    ap.add_argument("--turns", type=int, default=30)
    ap.add_argument("--wakes", type=int, default=10)
    ap.add_argument("--claude", default=shutil.which("claude") or os.path.expanduser("~/.local/bin/claude"))
    ap.add_argument("--user-config", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Stub)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    root = tempfile.mkdtemp(prefix="claude-idle-exit-")
    cwd = os.path.join(root, "work")
    os.makedirs(cwd)
    env = dict(os.environ, ANTHROPIC_BASE_URL="http://127.0.0.1:%d" % srv.server_address[1],
               ANTHROPIC_API_KEY="sk-stub", DISABLE_AUTOUPDATER="1", CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
               CLAUDE_CODE_MAX_RETRIES="0")
    for k in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN"):
        env.pop(k, None)
    if not a.user_config:
        env["CLAUDE_CONFIG_DIR"] = os.path.join(root, "config")
    if not a.claude or not os.path.exists(a.claude):
        # a worker with no Claude Code: the npm package, in this run's folder
        prefix = os.path.join(root, "npm")
        subprocess.run(["npm", "install", "-g", "--prefix", prefix, "@anthropic-ai/claude-code"], check=True,
                       stdout=subprocess.DEVNULL)
        a.claude = os.path.join(prefix, "bin", "claude")
    version = subprocess.run([a.claude, "--version"], capture_output=True, text=True, env=env).stdout.strip()
    out = {"claude": version, "idle": a.idle, "turns": a.turns, "host": os.uname().nodename,
           "cpus": os.cpu_count()}

    live = Chat(a.claude, env, cwd, str(uuid.uuid4()))
    live.turn()
    out["live_quiet_ms"] = {"p50": None}
    quiet = live_turns(live, a.turns)
    out["live_turn_no_idle_ms"] = {"p50": pct(quiet, .5), "p95": pct(quiet, .95)}

    # N idle chats, each after one turn, resident
    idle = []
    lock = threading.Lock()

    def start(_):
        c = Chat(a.claude, env, cwd, str(uuid.uuid4()))
        c.turn()
        with lock:
            idle.append(c)

    t0 = time.monotonic()
    threads = [threading.Thread(target=start, args=(i,)) for i in range(a.idle)]
    for i in range(0, len(threads), 10):
        batch = threads[i:i + 10]
        for t in batch:
            t.start()
        for t in batch:
            t.join()
    out["start_idle_s"] = round(time.monotonic() - t0, 1)
    time.sleep(5)
    pids = [c.p.pid for c in idle]
    total = rss_mb(pids)
    out["resident"] = {"idle_rss_mb_total": round(total), "idle_rss_mb_per_chat": round(total / len(idle), 1)}
    v = live_turns(live, a.turns)
    out["resident"]["live_turn_ms"] = {"p50": pct(v, .5), "p95": pct(v, .95)}
    warm = [idle[i].turn("next") for i in range(min(a.wakes, len(idle)))]
    out["resident"]["next_message_ms"] = {"p50": pct(warm, .5), "p95": pct(warm, .95)}

    # the idle exit: every idle chat's process ends, its transcript stays
    sids = [c.sid for c in idle]
    for c in idle:
        c.close()
    time.sleep(2)
    out["exited"] = {"idle_rss_mb_total": round(rss_mb(pids)), "idle_processes": sum(
        1 for p in pids if subprocess.run(["kill", "-0", str(p)], capture_output=True).returncode == 0)}
    v = live_turns(live, a.turns)
    out["exited"]["live_turn_ms"] = {"p50": pct(v, .5), "p95": pct(v, .95)}
    cold = []
    for sid in sids[:a.wakes]:
        t = time.monotonic()
        c = Chat(a.claude, env, cwd, sid, resume=True)
        c.turn("next")
        cold.append(time.monotonic() - t)
        c.close()
    out["exited"]["next_message_ms"] = {"p50": pct(cold, .5), "p95": pct(cold, .95)}
    live.close()
    del out["live_quiet_ms"]
    srv.shutdown()
    shutil.rmtree(root, ignore_errors=True)
    print(json.dumps(out, indent=None if a.json else 2))


if __name__ == "__main__":
    sys.exit(main())
