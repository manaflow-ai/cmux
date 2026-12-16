#!/usr/bin/env python3
"""cpu-duress: cmux NIGHTLY against Claude Code with N live chats streaming, CPU and RAM per process kind, one Mac.

Leo, 2026-11-29 ~02:15Z: "why is cmux still loading so high. we benched vs claude code. so keep optimizing against
that and keep thinking of ways. without regressing, ideally, but like. we need to just go. unless we're already
better. but we can do evern better than now." His Mac at 02:12Z, about 25 live agent sessions: renderer 101%,
`cmux-tui --headless` 55%, acpmux daemon 47%. The idle rivals rows (scripts/measure/rivals-idle.sh) measure one
signed-out first screen; this is the load he named.

A local stand-in model (Anthropic Messages, SSE) streams every reply: --rate text deltas a second of a few words each,
for --turn seconds, then ends the turn; the driver sends the next prompt as soon as a turn ends, so every chat streams
the whole window. Nothing reaches a real model or the network. Arms, one after the other on the same Mac:

  cmux         the NIGHTLY app (its own bundle, its own ACPMUX_HOME and config, a window on screen), N chats made on
               its own daemon (session/new, harness claude, policy approve-all), prompted over the daemon's socket.
               Measured: every process of the app's bundle and their descendants, by kind (main, renderer, gpu,
               acpmux, cmux-tui, harness = Claude Code and what it runs).
  claude-code  N Claude Code TUIs, each in its own pseudo-terminal (as N terminal tabs), each sent the same prompt
               loop by typing into it. Measured: every process of those trees. The terminal app that would draw them
               is not counted, so this arm is Claude Code's floor; cmux's number includes its own drawing.

Phases per arm: `idle` (N chats open, no turn, --idle s) then `stream` (all N streaming, --warm s unmeasured, then
--window s). CPU is % of one core over the window (sum of every process's user+system time, proc_pid_rusage), RSS
the sum at the window's end. `cmux_minus_harness` is cmux's own cost: its total less the Claude Code processes it
runs, the number to compare with claude-code's total when asking what cmux adds; `total` against `total` is what the
person's Mac pays.

Load arms (cmux arm only, --load-arms none,normal,nice10,background): after the stream window, the same streaming
chats under host CPU load, one load arm after another. Leo, 2026-11-30 (ask-1c94131fae): "cmux needs to fix these
problems at the source but also have them not affect rendering cycles. they seem to be doing so right now. which is
always bad." Each arm runs --load-per-core x cores `yes >/dev/null` spinners: `none` none (the host idle but for the
chats), `normal` at the default priority, `nice10` under `nice -n 10` (what leo-workspace#16606 gives the ssh
helpers), `background` under `taskpolicy -b` (Darwin background: CPU, disk and network throttled). One chat is shown
in the app (`cmux agent open`, the bundle's CLI) so the page counts frames, and each arm reads the visible chat's
frame p50/p95/p99 from the app daemon's always-on frame tally (`_acpmux/perf {op:"frames"}`, the same read as
`cmux debug perf frames`) and the renderer's CPU % from the sampler. The tally covers the last 300 s in 10 s slots, so
an arm lasts at least 310 s: a read at its end holds only that arm's frames.

  cpu-duress.py --out DIR --app /path/cmux NIGHTLY.app --claude /path/claude [--chats 25] [--arms cmux,claude-code]
                [--load-arms none,normal,nice10,background] [--load-per-core 4]
Writes DIR/report.json and DIR/REPORT.md, prints `CPU-DURESS {json}` per arm and phase. Touches only processes it
started (by pid) and the homes it made under DIR.
"""
from __future__ import annotations

import argparse
import http.server
import json
import os
import plistlib
import pty
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "perf-bench"))

KEY = "sk-ant-bench-placeholder-00000000000000"
MODEL = "claude-opus-5-5"
WORDS = ("the daemon reads each chat's events and the renderer draws the newest rows while the sidebar keeps "
         "every session's state current so a person sees which agent is working and which one waits on them").split()


# ---------------------------------------------------------------- stand-in model


class StandIn(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, rate: float, turn: float):
        super().__init__(("127.0.0.1", 0), Handler)
        self.rate, self.turn = rate, turn
        self.lock = threading.Lock()
        self.streams = 0
        self.deltas = 0
        self.other = 0

    def count(self, field: str, n: int = 1):
        with self.lock:
            setattr(self, field, getattr(self, field) + n)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def _json(self, code: int, body: dict):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.server.count("other")
        self._json(404, {"type": "error", "error": {"type": "not_found_error", "message": "stand-in"}})

    def do_HEAD(self):
        self.server.count("other")
        self.send_response(200)
        self.send_header("content-length", "0")
        self.end_headers()

    def do_POST(self):
        size = int(self.headers.get("content-length") or 0)
        raw = self.rfile.read(size) if size else b""
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            body = {}
        path = self.path.split("?", 1)[0]
        if path.endswith("/count_tokens"):
            self.server.count("other")
            return self._json(200, {"input_tokens": 100})
        if not path.endswith("/v1/messages"):
            self.server.count("other")
            return self._json(404, {"type": "error", "error": {"type": "not_found_error", "message": "stand-in"}})
        model = body.get("model") or MODEL
        usage = {"input_tokens": 100, "output_tokens": 1, "cache_read_input_tokens": 0,
                 "cache_creation_input_tokens": 0}
        mid = "msg_" + uuid.uuid4().hex[:20]
        # A side request (title, summary, a small fast model call) or a non-streaming one: a short answer at once.
        side = not body.get("stream") or int(body.get("max_tokens") or 0) <= 512
        if not body.get("stream"):
            self.server.count("other")
            return self._json(200, {"id": mid, "type": "message", "role": "assistant", "model": model,
                                    "content": [{"type": "text", "text": "Bench chat"}], "stop_reason": "end_turn",
                                    "stop_sequence": None, "usage": usage})
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("cache-control", "no-cache")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True

        def send(name, data):
            self.wfile.write(f"event: {name}\ndata: {json.dumps(data)}\n\n".encode())
            self.wfile.flush()

        try:
            send("message_start", {"type": "message_start", "message": {
                "id": mid, "type": "message", "role": "assistant", "model": model, "content": [],
                "stop_reason": None, "stop_sequence": None, "usage": usage}})
            send("content_block_start", {"type": "content_block_start", "index": 0,
                                         "content_block": {"type": "text", "text": ""}})
            if side:
                self.server.count("other")
                send("content_block_delta", {"type": "content_block_delta", "index": 0,
                                             "delta": {"type": "text_delta", "text": "Bench chat"}})
            else:
                self.server.count("streams")
                n = max(1, int(self.server.rate * self.server.turn))
                gap = 1.0 / self.server.rate
                start = time.monotonic()
                for i in range(n):
                    text = " ".join(WORDS[(i * 4 + k) % len(WORDS)] for k in range(4)) + " "
                    if i % 12 == 11:
                        text += "\n\n"
                    send("content_block_delta", {"type": "content_block_delta", "index": 0,
                                                 "delta": {"type": "text_delta", "text": text}})
                    self.server.count("deltas")
                    wait = start + (i + 1) * gap - time.monotonic()
                    if wait > 0:
                        time.sleep(wait)  # bench: the stand-in model's token pacing
            send("content_block_stop", {"type": "content_block_stop", "index": 0})
            send("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn",
                                                                       "stop_sequence": None},
                                   "usage": {"output_tokens": 50}})
            send("message_stop", {"type": "message_stop"})
        except (BrokenPipeError, ConnectionResetError):
            pass


def harness_env(base: dict, url: str, config_dir: str) -> dict:
    env = dict(base)
    env.update({
        "ANTHROPIC_BASE_URL": url, "ANTHROPIC_API_KEY": KEY, "CLAUDE_CONFIG_DIR": config_dir,
        "ANTHROPIC_MODEL": MODEL, "ANTHROPIC_SMALL_FAST_MODEL": MODEL, "DISABLE_AUTOUPDATER": "1",
        "DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
    })
    return env


def seed_claude_config(config_dir: str, folders: list[str]):
    """Claude Code's own state that skips its first-run screens: onboarding done, the bench key approved, each
    chat's folder trusted. Its settings file stays empty (no hooks, no MCP servers) in both arms."""
    os.makedirs(config_dir, exist_ok=True)
    state = {"hasCompletedOnboarding": True, "lastOnboardingVersion": "9.9.9", "numStartups": 1,
             "customApiKeyResponses": {"approved": [KEY[-20:]], "rejected": []},
             "bypassPermissionsModeAccepted": True, "hasSeenTasksHint": True,
             "projects": {f: {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True,
                              "allowedTools": []} for f in folders}}
    for name in (".claude.json",):
        with open(os.path.join(config_dir, name), "w") as handle:
            json.dump(state, handle)
    with open(os.path.join(config_dir, "settings.json"), "w") as handle:
        json.dump({}, handle)


# ---------------------------------------------------------------- sampling


class Sampler:
    """CPU and RSS of a process set re-read every --sample s, by kind."""

    def __init__(self, members, kind):
        self.members = members  # () -> {pid: cmd}
        self.kind = kind  # (cmd) -> str

    def window(self, seconds: float, step: float = 2.0) -> dict:
        import procs
        first: dict[int, int] = {}
        last: dict[int, int] = {}
        kinds: dict[int, str] = {}
        seen_at_start = set()
        start = time.monotonic()
        t = start
        initial = True
        while True:
            for pid, cmd in self.members().items():
                got = procs.counters(pid)
                if got is None:
                    continue
                cpu = got[1]
                if pid not in first:
                    first[pid] = cpu if initial else 0
                    if initial:
                        seen_at_start.add(pid)
                last[pid] = cpu
                kinds[pid] = self.kind(cmd)
            initial = False
            if t - start >= seconds:
                break
            t += step
            pause = t - time.monotonic()
            if pause > 0:
                time.sleep(pause)  # bench: sampling cadence
        wall = time.monotonic() - start
        rss = procs.resident_mb()
        by_kind: dict[str, dict] = {}
        for pid in last:
            row = by_kind.setdefault(kinds[pid], {"cpu_pct": 0.0, "rss_mb": 0.0, "processes": 0})
            row["cpu_pct"] += (last[pid] - first[pid]) / 1e9 / wall * 100
            row["rss_mb"] += rss.get(pid, 0.0)
            row["processes"] += 1
        for row in by_kind.values():
            row["cpu_pct"] = round(row["cpu_pct"], 1)
            row["rss_mb"] = round(row["rss_mb"], 1)
        total = {k: round(sum(r[k] for r in by_kind.values()), 1) for k in ("cpu_pct", "rss_mb", "processes")}
        return {"window_s": round(wall, 1), "total": total, "by_kind": dict(sorted(by_kind.items()))}


def tree(roots: set[int], table) -> dict[int, str]:
    kids: dict[int, list[tuple[int, str]]] = {}
    cmds = {}
    for pid, ppid, cmd in table:
        kids.setdefault(ppid, []).append((pid, cmd))
        cmds[pid] = cmd
    out = {}
    frontier = [p for p in roots if p in cmds]
    for p in frontier:
        out[p] = cmds[p]
    while frontier:
        parent = frontier.pop()
        for pid, cmd in kids.get(parent, []):
            if pid not in out:
                out[pid] = cmd
                frontier.append(pid)
    return out


HARNESS_MARKS = ("/claude", "claude-code", "@anthropic-ai", "claude_stdio")


def harness_kind(cmd: str) -> bool:
    exe = cmd.split(" ", 1)[0]
    return any(m in exe for m in HARNESS_MARKS) or os.path.basename(exe) in ("claude", "node")


# ---------------------------------------------------------------- the cmux arm


class Rpc:
    """A newline JSON-RPC client on the app's own daemon socket; notifications are read and dropped."""

    def __init__(self, path: str):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(path)
        self.f = self.s.makefile("rb")
        self.lock = threading.Lock()
        self.next = 0
        self.waiting: dict[int, list] = {}
        self.ended: dict[str, threading.Event] = {}
        self.updates = 0
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.f:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if "id" in m and ("result" in m or "error" in m):
                slot = self.waiting.pop(m["id"], None)
                if slot is not None:
                    slot.append(m)
                    slot[0].set()
            elif m.get("method") == "session/update":
                self.updates += 1
            elif "id" in m and m.get("method") == "session/request_permission":
                opts = (m.get("params") or {}).get("options") or []
                pick = next((o for o in opts if "allow" in str(o.get("kind"))), opts[0] if opts else {})
                self.send({"jsonrpc": "2.0", "id": m["id"],
                           "result": {"outcome": {"outcome": "selected", "optionId": pick.get("optionId")}}})

    def send(self, msg):
        with self.lock:
            self.s.sendall((json.dumps(msg) + "\n").encode())

    def call(self, method, params, timeout=120.0):
        ev = threading.Event()
        with self.lock:
            self.next += 1
            rid = self.next
        slot = [ev]
        self.waiting[rid] = slot
        self.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        if not ev.wait(timeout):
            raise TimeoutError(f"{method}: no answer in {timeout} s")
        m = slot[1]
        if "error" in m:
            raise RuntimeError(f"{method}: {m['error']}")
        return m["result"]


def prompt_loop(call, sid: str, stop: threading.Event, turns: list, errors: list):
    n = 0
    while not stop.is_set():
        n += 1
        try:
            call(sid, f"Turn {n}: write a long status report.")
            turns.append(1)
        except Exception as error:  # noqa: BLE001 - the report records it
            errors.append(f"{type(error).__name__}: {str(error)[:200]}")
            if stop.wait(2):
                return


def app_processes(app: str, extra_roots: set[int]):
    import procs
    roots = procs._roots(app)

    def members():
        table = procs.process_table()
        mine = {pid for pid, _pp, cmd in table if cmd.startswith(roots)} | extra_roots
        return tree(mine, table)
    return members


def cmux_kind(cmd: str) -> str:
    import procs
    if harness_kind(cmd):
        return "harness"
    return procs.kind_of(cmd)


# ---------------------------------------------------------------- host load arms

# The command prefix each load arm runs its spinners under; `none` runs none.
LOAD_PREFIX: dict[str, list[str] | None] = {
    "none": None,
    "normal": [],
    "nice10": ["nice", "-n", "10"],
    "background": ["taskpolicy", "-b"],
}
# The app daemon's frame tally reaches back this far (acpmux frame_tally.rs WINDOW_MS) in 10 s slots.
TALLY_WINDOW_S = 300
TALLY_SLOT_S = 10
# Variables that name another cmux to the bundle's CLI (CmuxNextControl LaunchIdentity.otherCmuxMarkers): a CI shell
# inside a cmux terminal must not send `agent open` to that app instead of the one this run launched.
OTHER_CMUX = ("CMUX_SOCKET_PATH", "CMUX_BUNDLE_ID", "CMUX_TAG", "MUX_AGENT_TOKEN_FILE")


def load_arms(text: str) -> list[str]:
    arms = [a for a in (text or "").split(",") if a]
    bad = [a for a in arms if a not in LOAD_PREFIX]
    if bad:
        raise ValueError(f"--load-arms takes {', '.join(LOAD_PREFIX)}; got {', '.join(bad)}")
    return arms


def load_argv(arm: str) -> list[str] | None:
    prefix = LOAD_PREFIX[arm]
    return None if prefix is None else [*prefix, "yes"]


def start_load(arm: str, count: int) -> list[subprocess.Popen]:
    """`count` spinners under the arm's prefix; each writes `y` lines to /dev/null as fast as one core runs."""
    argv = load_argv(arm)
    if argv is None:
        return []
    return [subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                             start_new_session=True) for _ in range(count)]


def stop_load(spinners: list[subprocess.Popen]):
    """Ends only the spinners start_load made (by pid) and reaps them."""
    for p in spinners:
        if p.poll() is None:
            p.terminate()
    for p in spinners:
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()


def frames_read(rpc) -> dict:
    """The visible chat's frame tally over the last 300 s, from the app's own daemon (changes nothing)."""
    try:
        got = rpc.call("_acpmux/perf", {"op": "frames"}, timeout=15)
    except Exception as error:  # noqa: BLE001 - an old daemon without the read: say so, keep measuring CPU
        return {"failed": f"{type(error).__name__}: {error}"}
    return (got or {}).get("visible_chat", got) if isinstance(got, dict) else {"failed": f"unexpected {got!r}"}


def show_chat(app_path: str, sid: str) -> dict:
    """Opens one chat in the app's window (`cmux agent open SID`), so its page draws and counts frames."""
    cli = os.path.join(app_path, "Contents/Resources/bin/cmux")
    env = {k: v for k, v in os.environ.items() if k not in OTHER_CMUX}
    try:
        done = subprocess.run([cli, "agent", "open", sid], capture_output=True, text=True, env=env, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as error:
        return {"ok": False, "error": f"{type(error).__name__}: {error}"}
    return {"ok": done.returncode == 0, "exit": done.returncode, "out": (done.stdout + done.stderr).strip()[-400:]}


def load_phase(arm: str, count: int, seconds: float, members, rpc) -> dict:
    spinners = start_load(arm, count)
    try:
        time.sleep(3)  # bench: the spinners reach full speed before the window
        row = Sampler(members, cmux_kind).window(seconds)
        row["frames"] = frames_read(rpc)
        row["loadavg_1m"] = round(os.getloadavg()[0], 1)
    finally:
        stop_load(spinners)
    renderer = row["by_kind"].get("renderer", {})
    row.update({"load": arm, "spinners": len(spinners), "argv": load_argv(arm),
                "renderer_cpu_pct": renderer.get("cpu_pct"),
                "frame_p95_ms": row["frames"].get("p95_ms"), "frames_counted": row["frames"].get("frames")})
    return row


def run_cmux(opts, url: str, work: str) -> dict:
    home = os.path.join(work, "next-arm")
    shutil.rmtree(home, ignore_errors=True)
    acp_home = os.path.join(home, "acpmux-home")
    os.makedirs(acp_home)
    # A macOS socket path holds 103 bytes (sun_path); a fleet step's work folder alone can be longer,
    # and the daemon cannot bind there. The socket goes in a short private folder instead.
    sock_dir = tempfile.mkdtemp(prefix="cd-", dir="/tmp")
    sock = os.path.join(sock_dir, "acp.sock")
    config = os.path.join(home, "cmux.json")
    with open(config, "w") as handle:
        json.dump({"updates": {"checkAutomatically": False, "downloadAutomatically": False}}, handle)
    folders = []
    for i in range(opts.chats):
        folders.append(os.path.realpath(os.path.join(home, "chats", f"c{i:02d}")))
        os.makedirs(folders[-1])
    claude_dir = os.path.join(home, "claude-config")
    seed_claude_config(claude_dir, folders)
    bindir = os.path.join(home, "bin")
    os.makedirs(bindir)
    os.symlink(opts.claude, os.path.join(bindir, "claude"))
    with open(os.path.join(opts.app, "Contents/Info.plist"), "rb") as handle:
        info = plistlib.load(handle)
    binary = os.path.join(opts.app, "Contents/MacOS", info["CFBundleExecutable"])
    env = harness_env(os.environ, url, claude_dir)
    env.update({"PATH": bindir + ":" + env.get("PATH", "/usr/bin:/bin"), "CMUX_NEXT_NO_ACTIVATE": "1",
                "CMUX_NEXT_CONFIG_FILE": config, "CMUX_MOCK_KEYCHAIN": "1",
                "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1400,900", "ACPMUX_HOME": acp_home, "ACPMUX_SOCKET": sock})
    log = open(os.path.join(home, "app.log"), "ab")
    app = subprocess.Popen([binary], env=env, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           start_new_session=True)
    out = {"arm": "cmux", "app": opts.app, "version": info.get("CFBundleShortVersionString"),
           "build": info.get("CFBundleVersion"), "chats": opts.chats}
    stop = threading.Event()
    members = app_processes(opts.app, {app.pid})
    try:
        started = start_own_daemon_if_absent(opts.app, env, sock, app, home)
        out["daemon"] = started
        time.sleep(5)  # bench: the app's first screen settles
        rpc = Rpc(sock)
        rpc.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
        sids = []
        for folder in folders:
            r = rpc.call("session/new", {"cwd": folder, "mcpServers": [],
                                         "_meta": {"acpmux": {"harness": "claude", "policy": "approve-all",
                                                              "model": MODEL}}}, timeout=180)
            sids.append(r["sessionId"])
        out["sessions"] = len(sids)
        if opts.load_arms:
            out["shown"] = show_chat(opts.app, sids[0])
        time.sleep(10)  # bench: harness start settles
        out["idle"] = Sampler(members, cmux_kind).window(opts.idle)
        turns, errors = [], []

        def call(sid, text):
            rpc.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]},
                     timeout=opts.turn * 4 + 120)
        threads = [threading.Thread(target=prompt_loop, args=(call, sid, stop, turns, errors), daemon=True)
                   for sid in sids]
        for th in threads:
            th.start()
        time.sleep(opts.warm)  # bench: every chat streaming before the window
        before = rpc.updates
        out["stream"] = Sampler(members, cmux_kind).window(opts.window)
        out["stream"]["session_updates_per_s"] = round((rpc.updates - before) / out["stream"]["window_s"], 1)
        if opts.profile > 0:
            out["profile"] = profile(members, cmux_kind, opts.profile, os.path.join(opts.out, "profile"))
        if opts.load_arms:
            out["stream"]["frames"] = frames_read(rpc)
            seconds = max(opts.window, TALLY_WINDOW_S + TALLY_SLOT_S)
            count = max(1, round(opts.load_per_core * (os.cpu_count() or 1)))
            out["load"] = []
            for arm in opts.load_arms:
                row = load_phase(arm, count, seconds, members, rpc)
                out["load"].append(row)
                print("CPU-DURESS-LOAD " + json.dumps({k: row.get(k) for k in (
                    "load", "spinners", "frame_p95_ms", "frames_counted", "renderer_cpu_pct", "loadavg_1m")}),
                    flush=True)
                time.sleep(TALLY_SLOT_S)  # bench: the load ends before the next arm starts
        out["turns_ended"], out["errors"] = len(turns), errors[:10]
    finally:
        stop.set()
        end_tree(members(), app)
        shutil.rmtree(sock_dir, ignore_errors=True)
    return out


APP_DAEMON_WAIT_S = 20
DAEMON_WAIT_S = 120


def daemon_start_argv(app_path: str) -> list[str]:
    """The bundle's own acpmux, started on the arm's home (`daemon start`: start unless one runs, wait until it
    accepts clients). The app starts its daemon only when an agent page or chat first asks for it, and a fresh
    profile with no chats may not ask before the bench does, so a fleet Mac run waited 120 s on a socket nobody
    bound (step d4a85bbf, app running). The CLI and the app resolve one daemon for one ACPMUX_HOME and
    ACPMUX_SOCKET (AcpmuxEnvironment), so the app adopts this daemon when it looks."""
    return [os.path.join(app_path, "Contents/Resources/bin/acpmux"), "daemon", "start"]


def start_own_daemon_if_absent(app_path: str, env: dict, sock: str, app: subprocess.Popen, home: str,
                               exists=os.path.exists, run=subprocess.run, clock=time.monotonic,
                               sleep=time.sleep) -> dict:
    """Waits APP_DAEMON_WAIT_S for the app to bind `sock`, then starts the bundle's acpmux on it (daemon_start_argv)
    and waits up to DAEMON_WAIT_S in all. Returns how the socket came up: {"by": "app" | "cli", ...}."""
    begin = clock()
    tried = None
    while not exists(sock):
        waited = clock() - begin
        if app.poll() is not None or waited > DAEMON_WAIT_S:
            raise RuntimeError(f"cmux: no daemon socket at {sock} within {DAEMON_WAIT_S} s (app exit {app.poll()}; "
                               f"own start {tried}); {app_log_tail(os.path.join(home, 'app.log'))}")
        if tried is None and waited > APP_DAEMON_WAIT_S:
            try:
                done = run(daemon_start_argv(app_path), env=env, capture_output=True, text=True, timeout=60)
                tried = {"exit": done.returncode, "out": (done.stdout + done.stderr).strip()[-300:]}
            except (OSError, subprocess.TimeoutExpired) as error:
                tried = {"error": f"{type(error).__name__}: {error}"}
            print("CPU-DURESS-DAEMON " + json.dumps({"socket": sock, "own_start": tried}), flush=True)
        sleep(0.2)  # bench: waiting for the daemon to bind its socket
    return {"by": "cli" if tried else "app", "waited_s": round(clock() - begin, 1), "own_start": tried}


def app_log_tail(path: str, lines: int = 8) -> str:
    """The app log's last lines, for a failure that names what the app did instead."""
    try:
        with open(path, "rb") as handle:
            tail = handle.read()[-4000:].decode("utf-8", "replace").splitlines()[-lines:]
    except OSError as error:
        return f"no app log ({error})"
    return "app log tail: " + " | ".join(line.strip() for line in tail if line.strip()) if tail else "app log empty"


PROFILE_KINDS = ("renderer", "main", "acpmux", "cmux-tui", "gpu")


def busiest(members, kind, seconds: float = 3.0) -> dict[str, int]:
    """The pid with the most CPU over a short look, per kind in PROFILE_KINDS."""
    import procs
    first = {pid: (procs.counters(pid) or (0, 0))[1] for pid in members()}
    time.sleep(seconds)  # bench: a short CPU look before sampling
    best: dict[str, tuple[int, int]] = {}
    for pid, cmd in members().items():
        k = kind(cmd)
        got = procs.counters(pid)
        if k not in PROFILE_KINDS or got is None or pid not in first:
            continue
        used = got[1] - first[pid]
        if k not in best or used > best[k][1]:
            best[k] = (pid, used)
    return {k: pid for k, (pid, _used) in best.items()}


def top_of_stack(text: str, limit: int = 25) -> list[dict]:
    """`sample`'s "Sort by top of stack" rows, idle waits dropped: the frames that burn CPU."""
    rows, on = [], False
    idle = ("__psynch_cvwait", "mach_msg2_trap", "kevent", "__semwait_signal", "__workq_kernreturn",
            "__select", "semaphore_wait_trap", "__psynch_mutexwait", "__ulock_wait", "poll", "__sigsuspend")
    for line in text.splitlines():
        if line.startswith("Sort by top of stack"):
            on = True
            continue
        if not on:
            continue
        if not line.strip():
            if rows:
                break
            continue
        match = re.match(r"\s+(.*?)\s+(\d+)$", line)
        if not match:
            continue
        frame, count = match.group(1), int(match.group(2))
        if any(frame.startswith(w) for w in idle):
            continue
        rows.append({"frame": frame[:160], "samples": count})
    rows.sort(key=lambda r: -r["samples"])
    return rows[:limit]


def profile(members, kind, seconds: float, folder: str) -> dict:
    """Under the streaming load, `sample` the busiest process of each kind at once for `seconds`; keep each
    full sample under `folder` and its top CPU frames in the report."""
    os.makedirs(folder, exist_ok=True)
    targets = busiest(members, kind)
    runs = {}
    for k, pid in targets.items():
        path = os.path.join(folder, f"{k}-{pid}.txt")
        runs[k] = (pid, path, subprocess.Popen(["sample", str(pid), str(int(seconds)), "1", "-mayDie", "-file", path],
                                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
    result = {}
    for k, (pid, path, proc) in runs.items():
        try:
            proc.wait(seconds + 120)
        except subprocess.TimeoutExpired:
            proc.kill()
        try:
            with open(path, errors="replace") as handle:
                text = handle.read()
        except OSError:
            result[k] = {"pid": pid, "failed": "no sample output"}
            continue
        result[k] = {"pid": pid, "file": os.path.relpath(path, os.path.dirname(folder)), "top": top_of_stack(text)}
    return result


def end_tree(found: dict[int, str], root: subprocess.Popen | None):
    if root is not None and root.poll() is None:
        root.terminate()
        try:
            root.wait(15)
        except subprocess.TimeoutExpired:
            pass
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in found:
            try:
                os.kill(pid, sig)
            except (ProcessLookupError, PermissionError):
                pass
        time.sleep(3)  # bench: processes we started exit


# ---------------------------------------------------------------- the Claude Code arm


class Tui:
    """One Claude Code TUI in its own pseudo-terminal; its output is read and dropped (a terminal would draw it)."""

    def __init__(self, claude: str, env: dict, cwd: str):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(cwd)
            os.execve(claude, [claude, "--model", MODEL], env)
        self.pid, self.fd = pid, fd
        self.bytes = 0
        self.buf = b""

    def pump(self):
        try:
            while select.select([self.fd], [], [], 0)[0]:
                chunk = os.read(self.fd, 1 << 16)
                if not chunk:
                    return
                self.bytes += len(chunk)
                self.buf = (self.buf + chunk)[-8192:]
        except OSError:
            pass

    def type(self, text: str):
        os.write(self.fd, text.encode())
        time.sleep(0.3)  # bench: let the TUI take the text before Enter
        os.write(self.fd, b"\r")


def run_claude_code(opts, url: str, work: str, stand: StandIn) -> dict:
    home = os.path.join(work, "claude-code")
    shutil.rmtree(home, ignore_errors=True)
    folders = []
    for i in range(opts.chats):
        folders.append(os.path.realpath(os.path.join(home, "chats", f"c{i:02d}")))
        os.makedirs(folders[-1])
    claude_dir = os.path.join(home, "claude-config")
    seed_claude_config(claude_dir, folders)
    env = harness_env({"HOME": home, "USER": os.environ.get("USER", ""), "TERM": "xterm-256color",
                       "COLUMNS": "120", "LINES": "40", "LANG": "en_US.UTF-8",
                       "PATH": os.path.dirname(opts.claude) + ":/usr/bin:/bin:/usr/sbin:/sbin"}, url, claude_dir)
    version = subprocess.run([opts.claude, "--version"], capture_output=True, text=True, env=env).stdout.strip()
    out = {"arm": "claude-code", "version": version, "chats": opts.chats,
           "scope": "Claude Code's own processes; the terminal app that would draw them is not counted"}
    tuis = [Tui(opts.claude, env, f) for f in folders]
    stop = threading.Event()
    pumping = threading.Event()

    def pump():
        while not pumping.is_set():
            for t in tuis:
                t.pump()
            time.sleep(0.05)  # bench: draining the ptys like a terminal would
    threading.Thread(target=pump, daemon=True).start()

    def members():
        import procs
        return tree({t.pid for t in tuis}, procs.process_table())
    try:
        time.sleep(15)  # bench: every TUI reaches its prompt
        out["idle"] = Sampler(members, lambda cmd: "harness" if harness_kind(cmd) else os.path.basename(
            cmd.split(" ", 1)[0])[:40]).window(opts.idle)
        streams_before = stand.streams

        def typer():
            # A TUI has no turn-ended event: each chat is sent its next prompt once its turn's time is up; the
            # TUI queues text typed while it streams, so a late turn is never left without the next prompt.
            n = 0
            while not stop.is_set():
                n += 1
                for t in tuis:
                    t.type(f"Turn {n}: write a long status report.")
                if stop.wait(opts.turn + 2):
                    return
        threading.Thread(target=typer, daemon=True).start()
        time.sleep(opts.warm)  # bench: every chat streaming before the window
        out["stream"] = Sampler(members, lambda cmd: "harness" if harness_kind(cmd) else os.path.basename(
            cmd.split(" ", 1)[0])[:40]).window(opts.window)
        out["turns_started"] = stand.streams - streams_before
        out["pty_bytes"] = sum(t.bytes for t in tuis)
        if out["turns_started"] == 0:
            out["errors"] = ["no TUI sent a model request; last screen: "
                             + tuis[0].buf.decode(errors="replace")[-600:]]
    finally:
        stop.set()
        pumping.set()
        found = members()
        for t in tuis:
            try:
                os.kill(t.pid, signal.SIGHUP)
            except ProcessLookupError:
                pass
        end_tree(found, None)
        for t in tuis:
            try:
                os.waitpid(t.pid, os.WNOHANG)
                os.close(t.fd)
            except OSError:
                pass
    return out


# ---------------------------------------------------------------- report


def own_cost(arm: dict, phase: str):
    row = arm.get(phase)
    if not row:
        return None
    harness = row["by_kind"].get("harness", {"cpu_pct": 0, "rss_mb": 0})
    return {"cpu_pct": round(row["total"]["cpu_pct"] - harness["cpu_pct"], 1),
            "rss_mb": round(row["total"]["rss_mb"] - harness["rss_mb"], 1)}


def markdown(report: dict) -> str:
    lines = [f"# cpu-duress: {report['chats']} chats, {report['host']}, {report['chip']}", "",
             f"Stand-in: {report['rate']} deltas/s per chat, {report['turn']} s turns; window {report['window']} s.",
             "", "| arm | phase | CPU % (one core) | RSS MB | processes | cmux own CPU % (less harness) |",
             "|---|---|---:|---:|---:|---:|"]
    for arm in report["arms"]:
        for phase in ("idle", "stream"):
            row = arm.get(phase)
            if not row:
                continue
            own = own_cost(arm, phase) if arm["arm"] == "cmux" else None
            lines.append(f"| {arm['arm']} | {phase} | {row['total']['cpu_pct']} | {row['total']['rss_mb']} | "
                         f"{row['total']['processes']} | {own['cpu_pct'] if own else ''} |")
    for arm in report["arms"]:
        if arm.get("load"):
            lines += ["", f"Host load arms ({arm['arm']}, {arm['chats']} chats streaming, one shown):", "",
                      "| load | spinners | visible chat frame p50 / p95 / p99 ms | frames | renderer CPU % | "
                      "app total CPU % | load avg 1m |", "|---|---:|---:|---:|---:|---:|---:|"]
            for row in arm["load"]:
                f = row.get("frames") or {}
                lines.append(f"| {row['load']} | {row['spinners']} | {f.get('p50_ms')} / {f.get('p95_ms')} / "
                             f"{f.get('p99_ms')} | {f.get('frames', f.get('failed'))} | {row.get('renderer_cpu_pct')}"
                             f" | {row['total']['cpu_pct']} | {row.get('loadavg_1m')} |")
    lines += ["", "By kind (stream):", ""]
    for arm in report["arms"]:
        row = arm.get("stream")
        if row:
            kinds = ", ".join(f"{k} {v['cpu_pct']}%" for k, v in row["by_kind"].items())
            lines.append(f"- {arm['arm']}: {kinds}")
    for arm in report["arms"]:
        for k, got in (arm.get("profile") or {}).items():
            lines += ["", f"Top CPU frames, {arm['arm']} {k} (pid {got.get('pid')}):", ""]
            lines += [f"- {r['samples']} {r['frame']}" for r in got.get("top", [])[:12]] or [f"- {got.get('failed')}"]
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True)
    ap.add_argument("--app", help="the cmux NIGHTLY .app")
    ap.add_argument("--claude", required=True, help="the Claude Code CLI")
    ap.add_argument("--arms", default="claude-code,cmux")
    ap.add_argument("--chats", type=int, default=25)
    ap.add_argument("--rate", type=float, default=20.0, help="text deltas a second per chat")
    ap.add_argument("--turn", type=float, default=40.0, help="seconds each reply streams")
    ap.add_argument("--idle", type=float, default=30.0)
    ap.add_argument("--warm", type=float, default=30.0)
    ap.add_argument("--window", type=float, default=90.0)
    ap.add_argument("--profile", type=float, default=0.0,
                    help="after the cmux stream window, `sample` its busiest renderer, main, acpmux, cmux-tui and gpu "
                         "process this many seconds while the chats still stream (0: off)")
    ap.add_argument("--load-arms", "--load_arms", dest="load_arms", default="",
                    help="cmux arm: after the stream window, the same chats under host load, one arm after another: "
                         "none, normal, nice10, background (taskpolicy -b); empty: off")
    ap.add_argument("--load-per-core", "--load_per_core", dest="load_per_core", type=float, default=4.0,
                    help="spinners per core in each loaded arm")
    opts = ap.parse_args()
    try:
        opts.load_arms = load_arms(opts.load_arms)
    except ValueError as error:
        ap.error(str(error))
    opts.claude = os.path.realpath(opts.claude)
    os.makedirs(opts.out, exist_ok=True)
    work = os.path.realpath(os.path.join(opts.out, "work"))
    os.makedirs(work, exist_ok=True)
    stand = StandIn(opts.rate, opts.turn)
    threading.Thread(target=stand.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{stand.server_address[1]}"
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    host = subprocess.run(["hostname", "-s"], capture_output=True, text=True).stdout.strip()
    report = {"schema": "cmux-cpu-duress/v1", "host": host, "chip": chip, "ncpu": os.cpu_count(),
              "chats": opts.chats, "rate": opts.rate, "turn": opts.turn, "window": opts.window, "arms": []}
    status = 0
    for arm in opts.arms.split(","):
        start_streams = stand.streams
        try:
            if arm == "cmux":
                if not opts.app:
                    raise RuntimeError("--app is required for the cmux arm")
                row = run_cmux(opts, url, work)
            elif arm == "claude-code":
                row = run_claude_code(opts, url, work, stand)
            else:
                raise RuntimeError(f"unknown arm {arm}")
        except Exception as error:  # noqa: BLE001 - one arm's failure is reported, the other arm still runs
            row = {"arm": arm, "failed": f"{type(error).__name__}: {error}"}
            status = 1
        row["model_streams"] = stand.streams - start_streams
        if row.get("stream") and row["model_streams"] == 0:
            row["failed"] = "no chat reached the stand-in model: the numbers are not a streaming load"
            status = 1
        if arm == "cmux":
            row["own"] = {p: own_cost(row, p) for p in ("idle", "stream")}
        report["arms"].append(row)
        safe_print("CPU-DURESS " + json.dumps(row), flush=True)
        time.sleep(10)  # bench: the Mac settles between arms
    with open(os.path.join(opts.out, "report.json"), "w") as handle:
        json.dump(report, handle, indent=1)
    md = markdown(report)
    with open(os.path.join(opts.out, "REPORT.md"), "w") as handle:
        handle.write(md)
    safe_print(md)
    stand.shutdown()
    sys.exit(status)


if __name__ == "__main__":
    main()
