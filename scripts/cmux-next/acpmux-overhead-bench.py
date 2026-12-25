#!/usr/bin/env python3
"""acpmux overhead bench: each harness raw vs through acpmux, same model, same prompt.

A local stand-in model answers every request at once with "ok" (Anthropic
Messages for Claude Code, OpenAI Responses for Codex, OpenAI chat completions
for OpenCode, Gemini streamGenerateContent for Antigravity), so a timing difference is the client side only: acpmux, or the
harness itself, never the model. Each run alternates raw and acpmux so machine
load hits both sides alike.

Raw drives the harness the way acpmux does, on the same wire:
  claude: `claude -p --input-format stream-json ...` (acpmux's claude_stdio args)
  codex:  `codex app-server` JSON-RPC (acpmux bridges it in process)
  opencode: `opencode acp` (ACP)
  antigravity: `agy acp` (ACP), signed in with `authenticate` gemini-api-key on a bench key, its
               Gemini endpoint the stand-in (GOOGLE_GEMINI_BASE_URL)
acpmux: an isolated daemon (its own ACPMUX_HOME) on the binary given with
--acpmux; session/new, then session/prompt over its socket.

Per run, milliseconds from the moment the client starts the session:
  ready   raw: the harness answered its handshake; acpmux: session/new answered
  first   the first answer text arrived (time to first token)
  end     the turn ended (prompt answered)
  warm_first / warm_end  a second prompt on the same session, from its send

--mode prewarm: the new chat typing prewarm (webviews newChatPrewarm.ts) instead. Both sides run
through acpmux, each run in a fresh folder, from the moment the person presses Enter (session/new):
  cold       session/new, then the prompt (today's Enter in a new chat with no hint)
  prewarmed  `_acpmux/prewarm` {harness, cwd, wait} first (the typing; not timed into Enter), then
             the same session/new and prompt; `pool_hit` 1 when session/new took the warm session
  ready / first / end  ms from Enter to session/new's answer, the first answer text, the turn's end
  warm_start           ms the hint took to have a ready session (the typing time it needs)
Then the idle cost of typing in 5 new chats in 5 folders and sending none: ready warm sessions
left and their RSS (`abandoned_ready`, `abandoned_rss_mb`).

--mode hibernate: an idle chat's hibernation (acpmux hub/idle.rs). n chats per harness, each attached
(the chat on screen), one turn each, then all left idle for --idle-wait seconds (default 135: the
2 min default and a margin). Per chat:
  procs / rss_mb   the agent's processes (its host, harness and MCP servers) and their RSS after the turn
  left             how many of those still run after the idle wait (0: hibernated)
  first            ms from the next prompt's send to its first answer text (a wake when hibernated);
                   every other chat first says `_acpmux/typing` on and waits 1 s (`typed` 1), as a
                   person typing does
  warm_first       the same for a prompt right after, the agent awake

--mode build-turn: an agent turn that runs a build (cpu_class.rs: the CPU class a session's harness
starts at). Claude Code only, through acpmux, each run a fresh session: the stand-in answers the
prompt with one Bash call running --build-cmd, then "ok". Per run:
  end     ms from the prompt's send to the turn's end (the build is most of it)
  pri     the base priority (`ps -o pri=`) of the shell Claude Code ran the build in: 4 is
          background (darwinbg), 31 the default class
  build_s the build's own seconds, as the shell measured them

--mode procs: what an open chat costs in processes, beside the harness alone. Per harness, n chats
held open after one turn each, raw (the harness run directly, as in a terminal) and through acpmux:
  procs / RSS MB per chat   the chat's process tree (raw: the harness and its children; acpmux: the
                            agent host, the harness and its MCP servers) and its resident memory
  harness process MB        the harness's own process alone
  idle CPU % per chat       CPU over 10 s with every chat open and nothing sent
  shared procs / RSS MB     acpmux only: the daemon and the processes under it outside every
                            chat's host tree (Claude Code's MCP servers start there, one per chat)
  machine RSS MB at n       every chat's tree plus the shared part
  left after close          processes still running 10 s after each chat closed (raw: stdin closed
                            and SIGTERM, as a terminal does; acpmux: session/close)
  kinds per chat            the processes per chat by program (MCP servers, hosts, helpers)
The floor row is the optimum: one process per chat, the harness itself at its raw size, nothing
shared and nothing left behind. PROCS-ROW and PROCS-GAP lines carry the same numbers as JSON.

Usage:
  acpmux-overhead-bench.py --acpmux PATH [--harness claude,codex,opencode,antigravity] [-n 20]
                           [--mode overhead|prewarm|hibernate|build-turn|procs] [--build-cmd CMD]
                           [--json OUT] [--md OUT]
"""

from __future__ import annotations

import argparse
import collections
import http.server
import json
import hashlib
import hmac
import os
import re
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

# ---------------------------------------------------------------- stand-in model


class StandIn(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.hits: dict[str, int] = {}
        self.lock = threading.Lock()
        # Model requests and their body bytes, for each run's share (`Counter`).
        self.requests = 0
        self.bytes = 0
        # --mode build-turn: the Bash command a prompt naming BUILD_TURN gets, and every tool
        # result the harness sent back, in order.
        self.build_cmd: str | None = None
        self.tool_results: list[str] = []
        # The tool turn (TOOL_TURN, every mode's third prompt): the call each turn is on and when the
        # stand-in finished sending it (index, perf_counter, by nonce), and the round trips measured,
        # the time from that to the harness's next model request carrying the call's output
        # (`tool_rt`). A turn makes `tool_calls` shell calls in a row, then gets "ok".
        self.tool_calls = 1
        self.tool_sent: dict[str, tuple[int, float]] = {}
        self.tool_done: set[str] = set()
        self.tool_rts: list[float] = []
        # Per call, the nice and scheduler priority (`ps -o nice=,pri=`) of the shell the harness ran
        # it in, as its output reported them (None when ps printed nothing). A tool that runs
        # reniced or in a background class is the acpmux priority regression (cmux#55856).
        self.tool_prios: list[tuple[int | None, int | None]] = []

    def hit(self, tag: str, size: int = 0):
        with self.lock:
            self.hits[tag] = self.hits.get(tag, 0) + 1
            if tag.startswith("POST "):
                self.requests += 1
                self.bytes += size

    def counts(self):
        with self.lock:
            return self.requests, self.bytes


def sse(events):
    out = []
    for name, data in events:
        if name:
            out.append(f"event: {name}\n")
        out.append(f"data: {data if isinstance(data, str) else json.dumps(data)}\n\n")
    return "".join(out).encode()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, code, body: bytes, ctype="application/json"):
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.server.hit("GET " + self.path.split("?")[0])
        if self.path.startswith("/v1/models"):
            return self.reply(200, json.dumps({"object": "list", "data": [{"id": "bench", "object": "model"}]}).encode())
        self.reply(404, b"{}")

    def do_HEAD(self):
        self.reply(200, b"")

    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            body = {}
        path = self.path.split("?")[0]
        self.server.hit("POST " + path, len(raw))
        # ACPMUX_BENCH_LOG=FILE: one line per model request (what each side asks the model).
        if os.environ.get("ACPMUX_BENCH_LOG"):
            with self.server.lock, open(os.environ["ACPMUX_BENCH_LOG"], "a") as f:
                f.write(json.dumps({"at": time.time(), "path": path, "ua": self.headers.get("user-agent"), "enc": self.headers.get("content-encoding"),
                                    "body": raw[:400000].decode("utf-8", "replace")}) + "\n")
        if path.endswith("/messages/count_tokens"):
            return self.reply(200, b'{"input_tokens": 10}')
        # Only a main-loop request (one that offers a shell tool) moves a tool turn on; a side
        # request, such as a title, that carries the turn's text is answered as usual.
        step = tool_turn_step(self.server, raw.decode("utf-8", "replace"), body) if offers_shell(path, body) else None
        if step is not None and self.tool_call(path, body, *step):
            return
        if path.endswith("/messages"):
            return self.anthropic(body)
        if path.endswith("/responses"):
            return self.openai_responses(body)
        if path.endswith("/chat/completions"):
            return self.chat(body)
        if path.endswith(":streamGenerateContent") or path.endswith(":generateContent"):
            return self.gemini(path)
        if path.endswith(":countTokens"):
            return self.reply(200, b'{"totalTokens": 10}')
        self.reply(404, b"{}")

    def code_mode_call(self, nonce, cmd):
        """A Codex code-mode `exec` call whose JavaScript runs CMD through the nested shell tool
        and returns its output, so the round trip still covers a real shell the harness spawned."""
        js = (f"const r = await tools.exec_command({{cmd: {json.dumps(cmd)}}});\n"
              "text(typeof r === 'string' ? r : (r.output ?? JSON.stringify(r)));\n")
        rid = "resp_bench_" + nonce
        item = {"type": "custom_tool_call", "id": "ctc_" + nonce, "call_id": "call_" + nonce,
                "name": "exec", "input": js, "status": "completed"}
        usage = {"input_tokens": 10, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 1,
                 "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 11}
        self.reply(200, sse([
            ("response.created", {"type": "response.created", "response": {"id": rid, "status": "in_progress"}}),
            ("response.output_item.added", {"type": "response.output_item.added", "output_index": 0,
                                            "item": {**item, "status": "in_progress", "input": ""}}),
            ("response.custom_tool_call_input.delta", {"type": "response.custom_tool_call_input.delta",
                                                       "output_index": 0, "item_id": item["id"], "delta": js}),
            ("response.output_item.done", {"type": "response.output_item.done", "output_index": 0, "item": item}),
            ("response.completed", {"type": "response.completed",
                                    "response": {"id": rid, "status": "completed", "output": [item], "usage": usage}}),
        ]), "text/event-stream")
        return True

    def tool_call(self, path, body, nonce, i=0) -> bool:
        """Answer a tool turn's main-loop request with one shell call running TOOL_TURN_CMD (its output
        is the nonce reversed, which the prompt never holds), in the API this path speaks, with the
        shell tool the harness offered. False: no shell tool offered (a side request): answer as usual."""
        cmd = tool_turn_cmd(nonce, i)
        tools = body.get("tools") or []
        nonce = f"{nonce}{i}"  # each call's ids differ
        if path.endswith("/messages") and body.get("stream"):
            if not any(t.get("name") == "Bash" for t in tools):
                return False
            model = body.get("model", "claude-bench")
            usage = {"input_tokens": 10, "output_tokens": 1, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0}
            self.reply(200, sse(tool_use_events(model, usage, {"command": cmd, "description": "bench"})), "text/event-stream")
            return True
        if path.endswith("/responses"):
            names = responses_tool_names(body)
            if "exec" in names and "exec_command" not in names:
                # Codex 0.172+ code mode: its one tool is `exec` (JavaScript in a V8 isolate) and
                # the shell is a nested tool on `tools`, so the shell call goes through it.
                return self.code_mode_call(nonce, cmd)
            if "exec_command" in names:
                name, arguments = "exec_command", {"cmd": cmd}
            elif "shell_command" in names:
                name, arguments = "shell_command", {"command": cmd}
            elif "shell" in names:
                name, arguments = "shell", {"command": ["bash", "-lc", cmd]}
            else:
                return False
            rid = "resp_bench_" + nonce
            item = {"type": "function_call", "id": "fc_" + nonce, "call_id": "call_" + nonce, "name": name,
                    "arguments": json.dumps(arguments), "status": "completed"}
            usage = {"input_tokens": 10, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 1,
                     "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 11}
            self.reply(200, sse([
                ("response.created", {"type": "response.created", "response": {"id": rid, "status": "in_progress"}}),
                ("response.output_item.added", {"type": "response.output_item.added", "output_index": 0,
                                                "item": {**item, "status": "in_progress", "arguments": ""}}),
                ("response.output_item.done", {"type": "response.output_item.done", "output_index": 0, "item": item}),
                ("response.completed", {"type": "response.completed",
                                        "response": {"id": rid, "status": "completed", "output": [item], "usage": usage}}),
            ]), "text/event-stream")
            return True
        if path.endswith("/chat/completions") and body.get("stream"):
            bash = next((t.get("function") for t in tools if isinstance(t, dict)
                         and (t.get("function") or {}).get("name") == "bash"), None)
            if bash is None:
                return False
            # Only the arguments its schema has: pi's bash takes command (and timeout), OpenCode's
            # also a description.
            props = (bash.get("parameters") or {}).get("properties") or {}
            args = {k: v for k, v in {"command": cmd, "description": "bench"}.items() if k in props or not props}
            base = {"id": "chatcmpl-bench", "object": "chat.completion.chunk", "created": int(time.time()),
                    "model": body.get("model", "bench")}
            call = {"index": 0, "id": "call_" + nonce, "type": "function",
                    "function": {"name": "bash", "arguments": json.dumps(args)}}
            self.reply(200, sse([
                (None, {**base, "choices": [{"index": 0, "delta": {"role": "assistant", "tool_calls": [call]},
                                             "finish_reason": None}]}),
                (None, {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}],
                        "usage": {"prompt_tokens": 10, "completion_tokens": 1, "total_tokens": 11}}),
                (None, "[DONE]"),
            ]), "text/event-stream")
            return True
        if path.endswith(":streamGenerateContent"):
            decls = [d for t in tools if isinstance(t, dict) for d in t.get("functionDeclarations") or []]
            shell = next((d for d in decls if "shell" in (d.get("name") or "")
                          or (d.get("name") or "") in ("run_command", "bash")), None)
            if not shell:
                return False
            # The arguments its schema asks for: Antigravity's run_command takes CommandLine, toolSummary
            # and WaitMsBeforeAsync and refuses any other; Gemini CLI's run_shell_command takes command.
            props = (shell.get("parametersJsonSchema") or shell.get("parameters") or {}).get("properties") or {}
            known = {"CommandLine": cmd, "command": cmd, "toolSummary": "bench", "description": "bench",
                     "WaitMsBeforeAsync": 10000}
            args = {k: v for k, v in known.items() if k in props} or {"command": cmd}
            model = path.rsplit("/", 1)[-1].split(":")[0]
            chunk = {"candidates": [{"content": {"role": "model", "parts": [
                {"functionCall": {"name": shell.get("name"), "args": args}}]},
                "finishReason": "STOP", "index": 0}],
                "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 1, "totalTokenCount": 11},
                "modelVersion": model}
            self.reply(200, sse([(None, chunk)]), "text/event-stream")
            return True
        return False

    def gemini(self, path):
        # Gemini's generateContent (Antigravity: `POST /v1beta/models/<model>:streamGenerateContent?alt=sse`).
        model = path.rsplit("/", 1)[-1].split(":")[0]
        chunk = {"candidates": [{"content": {"role": "model", "parts": [{"text": "ok"}]}, "finishReason": "STOP", "index": 0}],
                 "usageMetadata": {"promptTokenCount": 10, "candidatesTokenCount": 1, "totalTokenCount": 11},
                 "modelVersion": model}
        if path.endswith(":generateContent"):
            return self.reply(200, json.dumps(chunk).encode())
        self.reply(200, sse([(None, chunk)]), "text/event-stream")

    def anthropic(self, body):
        model = body.get("model", "claude-bench")
        usage = {"input_tokens": 10, "output_tokens": 1, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0}
        call = build_call(self.server, body)
        if call is not None and body.get("stream"):
            return self.reply(200, sse(tool_use_events(model, usage, call)), "text/event-stream")
        if not body.get("stream"):
            msg = {"id": "msg_bench", "type": "message", "role": "assistant", "model": model,
                   "content": [{"type": "text", "text": "ok"}], "stop_reason": "end_turn",
                   "stop_sequence": None, "usage": usage}
            return self.reply(200, json.dumps(msg).encode())
        events = [
            ("message_start", {"type": "message_start", "message": {"id": "msg_bench", "type": "message", "role": "assistant",
                                                                     "model": model, "content": [], "stop_reason": None,
                                                                     "stop_sequence": None, "usage": usage}}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ok"}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                               "usage": {"output_tokens": 1}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        self.reply(200, sse(events), "text/event-stream")

    def openai_responses(self, body):
        rid, iid = "resp_bench", "msg_bench"
        usage = {"input_tokens": 10, "input_tokens_details": {"cached_tokens": 0}, "output_tokens": 1,
                 "output_tokens_details": {"reasoning_tokens": 0}, "total_tokens": 11}
        item = {"type": "message", "id": iid, "role": "assistant", "status": "completed",
                "content": [{"type": "output_text", "text": "ok", "annotations": []}]}
        events = [
            ("response.created", {"type": "response.created", "response": {"id": rid, "status": "in_progress"}}),
            ("response.output_item.added", {"type": "response.output_item.added", "output_index": 0,
                                            "item": {**item, "status": "in_progress", "content": []}}),
            ("response.content_part.added", {"type": "response.content_part.added", "item_id": iid, "output_index": 0,
                                             "content_index": 0, "part": {"type": "output_text", "text": "", "annotations": []}}),
            ("response.output_text.delta", {"type": "response.output_text.delta", "item_id": iid, "output_index": 0,
                                            "content_index": 0, "delta": "ok"}),
            ("response.output_text.done", {"type": "response.output_text.done", "item_id": iid, "output_index": 0,
                                           "content_index": 0, "text": "ok"}),
            ("response.output_item.done", {"type": "response.output_item.done", "output_index": 0, "item": item}),
            ("response.completed", {"type": "response.completed",
                                    "response": {"id": rid, "status": "completed", "output": [item], "usage": usage}}),
        ]
        self.reply(200, sse(events), "text/event-stream")

    def chat(self, body):
        model = body.get("model", "bench")
        base = {"id": "chatcmpl-bench", "object": "chat.completion.chunk", "created": int(time.time()), "model": model}
        if not body.get("stream"):
            msg = {**base, "object": "chat.completion",
                   "choices": [{"index": 0, "message": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}],
                   "usage": {"prompt_tokens": 10, "completion_tokens": 1, "total_tokens": 11}}
            return self.reply(200, json.dumps(msg).encode())
        events = [
            (None, {**base, "choices": [{"index": 0, "delta": {"role": "assistant", "content": "ok"}, "finish_reason": None}]}),
            (None, {**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 10, "completion_tokens": 1, "total_tokens": 11}}),
            (None, "[DONE]"),
        ]
        self.reply(200, sse(events), "text/event-stream")


# The prompt of a --mode build-turn run: the stand-in answers it with one Bash call.
BUILD_TURN = "BUILD_TURN: run the build."

# The tool turn, every overhead run's third prompt: the stand-in answers its first main-loop request
# with a shell call, each output with the next call until --tool-calls of them ran (default 5), then
# "ok". Each call also prints the nice and scheduler priority it ran at (`tool_nice`, `tool_pri`). The nonce ties the call to its
# output: the command prints the nonce reversed, which no prompt holds, so a request that carries it
# carries the tool result. The time from the call sent to that request is `tool_rt`: the harness
# running the call, and everything acpmux puts on that path (its gate, its hooks), the model left out.
TOOL_TURN = "TOOL_TURN k="
TOOL_TURN_RE = re.compile(re.escape(TOOL_TURN) + r"([a-z0-9]{12})")


def tool_turn_prompt() -> str:
    return f"{TOOL_TURN}{uuid.uuid4().hex[:12]}: run the shell command and reply ok."


def tool_turn_cmd(nonce: str, i: int = 0) -> str:
    """Call i of a tool turn: prints `res-<nonce reversed>-<i> prio <nice> <pri>`, the priority of the
    shell the harness ran it in ($$), the way any tool the agent runs (git, a test, a build) inherits it."""
    return f"echo res-$(echo {nonce} | rev)-{i} prio $(ps -o nice=,pri= -p $$)"


def responses_tool_names(body) -> set:
    """Every tool name a Responses request offers: its top-level `tools`, and (Codex 0.172+) the
    tools of an `additional_tools` input item, grouped in namespaces."""
    names = set()

    def walk(tools):
        for t in tools or []:
            if isinstance(t, dict):
                if t.get("type") == "namespace":
                    walk(t.get("tools"))
                elif t.get("name"):
                    names.add(t["name"])

    walk(body.get("tools"))
    for item in body.get("input") or []:
        if isinstance(item, dict) and item.get("type") == "additional_tools":
            walk(item.get("tools"))
    return names


def offers_shell(path: str, body) -> bool:
    """The request offers the shell tool Handler.tool_call answers with (a main-loop request)."""
    tools = [t for t in body.get("tools") or [] if isinstance(t, dict)]
    if path.endswith("/messages"):
        return bool(body.get("stream")) and any(t.get("name") == "Bash" for t in tools)
    if path.endswith("/responses"):
        if body.get("model") not in (None, MODELS["codex"]):
            return False  # a side model's request (Codex's small model offers the same tools)
        return bool(responses_tool_names(body) & {"exec", "exec_command", "shell_command", "shell"})
    if path.endswith("/chat/completions"):
        return bool(body.get("stream")) and any((t.get("function") or {}).get("name") == "bash" for t in tools)
    if path.endswith(":streamGenerateContent"):
        return any("shell" in (d.get("name") or "") or (d.get("name") or "") in ("run_command", "bash")
                   for t in tools for d in t.get("functionDeclarations") or [])
    return False


def tool_turn_step(server, text: str, body) -> tuple[str, int] | None:
    """(nonce, call index) of a tool turn's next call to make, or None (answer as usual). A request
    that carries the output of the call in flight records its round trip and priority (once), then
    gets the next call, until the turn has made `server.tool_calls` of them."""
    found = TOOL_TURN_RE.findall(text)
    if not found:
        return None
    nonce = found[-1]
    with server.lock:
        state = server.tool_sent.get(nonce)
        if state is None:
            if nonce in server.tool_done:
                return None
            # Claimed here, under the lock that checked it, so a second request with the nonce gets
            # "ok" and a result that comes back before the reply's last byte still finds its start.
            server.tool_sent[nonce] = (0, time.perf_counter())
            return nonce, 0
        i, sent = state
        m = re.search(rf"res-{nonce[::-1]}-{i}(?!\d)(?: prio +(-?\d+) +(-?\d+))?", text)
        if not m:
            return None  # the call went out already (a retry): answer "ok"
        now = time.perf_counter()
        server.tool_rts.append(ms(sent, now))
        server.tool_prios.append((int(m.group(1)) if m.group(1) else None, int(m.group(2)) if m.group(2) else None))
        if i + 1 < server.tool_calls:
            server.tool_sent[nonce] = (i + 1, now)
            return nonce, i + 1
        del server.tool_sent[nonce]
        server.tool_done.add(nonce)
    return None


def build_call(server, body):
    """The Bash input a main-loop request of a build turn gets, or None (answer "ok").

    Only a request that offers the Bash tool (a side request, such as a title, offers none) and
    whose last user message is the build prompt itself, not the tool result that follows it.
    Claude Code may end its messages with a system one (its environment), so the last user
    message is looked for, never the last message."""
    if not server.build_cmd or not any(t.get("name") == "Bash" for t in body.get("tools") or []):
        return None
    users = [m for m in body.get("messages") or [] if m.get("role") == "user"]
    content = users[-1].get("content") if users else None
    blocks = content if isinstance(content, list) else [{"type": "text", "text": content or ""}]
    results = [b for b in blocks if isinstance(b, dict) and b.get("type") == "tool_result"]
    if results:
        for r in results:
            inner = r.get("content")
            text = inner if isinstance(inner, str) else "".join(
                c.get("text", "") for c in inner or [] if isinstance(c, dict))
            with server.lock:
                server.tool_results.append(text)
        return None
    if not any(BUILD_TURN in (b.get("text") or "") for b in blocks if isinstance(b, dict)):
        return None
    return {"command": server.build_cmd, "description": "Run the build", "timeout": 600000}


def tool_use_events(model, usage, call):
    tid = "toolu_bench_" + uuid.uuid4().hex[:12]
    return [
        ("message_start", {"type": "message_start", "message": {"id": "msg_bench", "type": "message", "role": "assistant",
                                                                 "model": model, "content": [], "stop_reason": None,
                                                                 "stop_sequence": None, "usage": usage}}),
        ("content_block_start", {"type": "content_block_start", "index": 0,
                                 "content_block": {"type": "tool_use", "id": tid, "name": "Bash", "input": {}}}),
        ("content_block_delta", {"type": "content_block_delta", "index": 0,
                                 "delta": {"type": "input_json_delta", "partial_json": json.dumps(call)}}),
        ("content_block_stop", {"type": "content_block_stop", "index": 0}),
        ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "tool_use", "stop_sequence": None},
                           "usage": {"output_tokens": 1}}),
        ("message_stop", {"type": "message_stop"}),
    ]


# ---------------------------------------------------------------- line pipes


class Lines:
    """Newline-delimited JSON over a pipe or socket, read on a thread, timestamped."""

    def __init__(self, reader, writer, approve=False):
        self.writer = writer
        self.lock = threading.Condition()
        self.items: list[tuple[float, dict]] = []
        self.closed = False
        # A raw harness's own permission asks, allowed as they come (as a terminal run with its
        # skip-permissions flag never asks): acpmux's side runs at policy approve-all.
        self.approve = approve
        self.write_lock = threading.Lock()
        threading.Thread(target=self._pump, args=(reader,), daemon=True).start()

    def _pump(self, reader):
        for line in reader:
            t = time.perf_counter()
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if self.approve:
                reply = approval(msg)
                if reply is not None:
                    try:
                        self.send(reply)
                    except (OSError, ValueError):
                        pass
            with self.lock:
                self.items.append((t, msg))
                self.lock.notify_all()
        with self.lock:
            self.closed = True
            self.lock.notify_all()

    def send(self, msg: dict):
        with self.write_lock:
            self.writer.write((json.dumps(msg) + "\n").encode())
            self.writer.flush()

    def wait(self, pred, timeout=60.0, start=0) -> tuple[float, dict, int]:
        """The first message from index `start` that `pred` accepts: (time, msg, next index)."""
        deadline = time.monotonic() + timeout
        i = start
        with self.lock:
            while True:
                while i < len(self.items):
                    t, m = self.items[i]
                    i += 1
                    if pred(m):
                        return t, m, i
                if self.closed:
                    raise RuntimeError("closed before the awaited message")
                left = deadline - time.monotonic()
                if left <= 0:
                    raise TimeoutError("timed out waiting")
                self.lock.wait(left)

    def mark(self) -> int:
        with self.lock:
            return len(self.items)


def approval(msg: dict) -> dict | None:
    """The allowing answer to a harness's permission ask on its own wire, or None for any other line:
    Claude Code's `can_use_tool` control request, Codex app-server's approval requests, ACP's
    `session/request_permission` (its first allow option)."""
    if msg.get("type") == "control_request":
        req = msg.get("request") or {}
        if req.get("subtype") == "can_use_tool":
            return {"type": "control_response", "response": {
                "subtype": "success", "request_id": msg.get("request_id"),
                "response": {"behavior": "allow", "updatedInput": req.get("input") or {}}}}
        return None
    method, rid = msg.get("method"), msg.get("id")
    if rid is None or not isinstance(method, str):
        return None
    if method in ("item/commandExecution/requestApproval", "item/fileChange/requestApproval"):
        return {"jsonrpc": "2.0", "id": rid, "result": {"decision": "accept"}}
    if method in ("execCommandApproval", "applyPatchApproval"):
        return {"jsonrpc": "2.0", "id": rid, "result": {"decision": "approved"}}
    if method == "session/request_permission":
        options = (msg.get("params") or {}).get("options") or []
        pick = next((o for o in options if str(o.get("kind", "")).startswith("allow")), options[0] if options else None)
        if pick is None:
            return None
        return {"jsonrpc": "2.0", "id": rid, "result": {"outcome": {"outcome": "selected", "optionId": pick.get("optionId")}}}
    return None


class SockFile:
    def __init__(self, sock):
        self.sock = sock

    def write(self, b):
        self.sock.sendall(b)

    def flush(self):
        pass


def ms(a, b):
    return round((b - a) * 1000.0, 2)


# ---------------------------------------------------------------- raw drivers


def spawn(argv, env, cwd):
    return subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            env=env, cwd=cwd, bufsize=0)


def stop(p):
    try:
        p.stdin.close()
    except OSError:
        pass
    try:
        p.terminate()
        p.wait(5)
    except Exception:
        p.kill()


# Not benched: Cursor (`cursor-agent acp`). Its model traffic is Cursor's own RPC protocol to
# CURSOR_API_ENDPOINT (default api2.cursor.sh), not a public model API a stand-in can answer, so a
# raw-vs-acpmux timing here would measure Cursor's servers, not the client side.

# The model each harness runs, on both sides: acpmux gets it as `_meta.acpmux.model`, raw
# as its own flag or config. A real model id, so each harness builds the prompt it builds for
# a real chat (the stand-in answers any id).
# Antigravity runs its own default model on both sides (the stand-in answers any Gemini model).
MODELS = {"claude": "claude-opus-5-5", "codex": "gpt-6.1-sol", "opencode": "bench/m", "antigravity": None,
          "gemini": None, "pi": None}


def model_meta(harness):
    """`_meta.acpmux`'s model for `harness`: none for one that runs its own default (Antigravity)."""
    return {"model": MODELS[harness]} if MODELS.get(harness) else {}


def raw_claude(env, cwd, keep=None):
    t0 = time.perf_counter()
    argv = ["claude", "-p", "--model", MODELS["claude"], "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio",
            "--session-id", str(uuid.uuid4()), "--dangerously-skip-permissions"]
    p = spawn(argv, env, cwd)
    io = Lines(p.stdout, p.stdin, approve=True)
    try:
        io.send({"type": "control_request", "request_id": "boot-1",
                 "request": {"subtype": "initialize", "hooks": {}}})
        t_ready, _, i = io.wait(lambda m: m.get("type") == "control_response")
        out = {"ready": ms(t0, t_ready)}

        def turn(start, text):
            ts = time.perf_counter()
            io.send({"type": "user", "message": {"role": "user", "content": [{"type": "text", "text": text}]}})
            tf, _, j = io.wait(lambda m: m.get("type") == "stream_event"
                               and m.get("event", {}).get("type") == "content_block_delta", start=start)
            te, _, j = io.wait(lambda m: m.get("type") == "result", start=j)
            return ts, tf, te, j

        _, tf, te, i = turn(i, "Reply with ok.")
        out["first"], out["end"] = ms(t0, tf), ms(t0, te)
        if keep is not None:
            keep.append(p)
            return out
        ts, tf, te, i = turn(i, "Again: reply with ok.")
        out["warm_first"], out["warm_end"] = ms(ts, tf), ms(ts, te)
        ts, tf, te, i = turn(i, tool_turn_prompt())
        out["tool_end"] = ms(ts, te)
        return out
    finally:
        # --mode procs keeps the harness open after its first turn (`keep`) and stops it itself.
        if keep is None or p not in keep:
            stop(p)


def raw_codex(env, cwd, keep=None):
    t0 = time.perf_counter()
    p = spawn(["codex", "app-server"], env, cwd)
    io = Lines(p.stdout, p.stdin, approve=True)
    try:
        io.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                 "params": {"clientInfo": {"name": "acpmux-bench", "version": "1"}}})
        io.wait(lambda m: m.get("id") == 1)
        io.send({"jsonrpc": "2.0", "method": "initialized"})
        io.send({"jsonrpc": "2.0", "id": 2, "method": "thread/start", "params": {"cwd": cwd}})
        t_ready, m, i = io.wait(lambda m: m.get("id") == 2)
        if "error" in m:
            raise RuntimeError(f"thread/start: {m['error']}")
        thread = m["result"]["thread"]["id"]
        out = {"ready": ms(t0, t_ready)}

        def turn(start, rid, text):
            ts = time.perf_counter()
            io.send({"jsonrpc": "2.0", "id": rid, "method": "turn/start",
                     "params": {"threadId": thread, "input": [{"type": "text", "text": text}]}})
            tf, _, j = io.wait(lambda m: m.get("method") == "item/agentMessage/delta", start=start)
            te, _, j = io.wait(lambda m: m.get("method") == "turn/completed", start=j)
            return ts, tf, te, j

        _, tf, te, i = turn(i, 3, "Reply with ok.")
        out["first"], out["end"] = ms(t0, tf), ms(t0, te)
        if keep is not None:
            keep.append(p)
            return out
        ts, tf, te, i = turn(i, 4, "Again: reply with ok.")
        out["warm_first"], out["warm_end"] = ms(ts, tf), ms(ts, te)
        ts, tf, te, i = turn(i, 5, tool_turn_prompt())
        out["tool_end"] = ms(ts, te)
        return out
    finally:
        # --mode procs keeps the harness open after its first turn (`keep`) and stops it itself.
        if keep is None or p not in keep:
            stop(p)


def acp_turn(io, start, rid, session, text, first="agent_message_chunk"):
    """One prompt: (sent, first `first` update (`any`: any session update), its answer, next index)."""
    ts = time.perf_counter()
    io.send({"jsonrpc": "2.0", "id": rid, "method": "session/prompt",
             "params": {"sessionId": session, "prompt": [{"type": "text", "text": text}]}})
    tf, _, j = io.wait(lambda m: m.get("method") == "session/update"
                       and m.get("params", {}).get("sessionId") == session
                       and first in ("any", m["params"].get("update", {}).get("sessionUpdate")), start=start)
    te, m, j = io.wait(lambda m: m.get("id") == rid and "method" not in m, start=start)
    if "error" in m:
        raise RuntimeError(f"session/prompt: {m['error']}")
    return ts, tf, max(te, tf), j


def raw_opencode(env, cwd, keep=None):
    return raw_acp(["opencode", "acp"], env, cwd, keep)


def raw_acp(argv, env, cwd, keep=None):
    """An ACP agent that needs no sign-in, raw: initialize, session/new, the turns."""
    t0 = time.perf_counter()
    p = spawn(argv, env, cwd)
    io = Lines(p.stdout, p.stdin, approve=True)
    try:
        io.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                 "params": {"protocolVersion": 1, "clientCapabilities": {}}})
        io.wait(lambda m: m.get("id") == 1)
        io.send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": cwd, "mcpServers": []}})
        t_ready, m, i = io.wait(lambda m: m.get("id") == 2)
        if "error" in m:
            raise RuntimeError(f"session/new: {m['error']}")
        sid = m["result"]["sessionId"]
        out = {"ready": ms(t0, t_ready)}
        _, tf, te, i = acp_turn(io, i, 3, sid, "Reply with ok.")
        out["first"], out["end"] = ms(t0, tf), ms(t0, te)
        if keep is not None:
            keep.append(p)
            return out
        ts, tf, te, i = acp_turn(io, i, 4, sid, "Again: reply with ok.")
        out["warm_first"], out["warm_end"] = ms(ts, tf), ms(ts, te)
        ts, tf, te, i = acp_turn(io, i, 5, sid, tool_turn_prompt(), first="any")
        out["tool_end"] = ms(ts, te)
        return out
    finally:
        # --mode procs keeps the harness open after its first turn (`keep`) and stops it itself.
        if keep is None or p not in keep:
            stop(p)


def raw_pi(env, cwd, keep=None):
    # pi through its ACP adapter, as acpmux's pi profile runs it (harnesses/pi.toml: `pi-acp`).
    return raw_acp(["pi-acp"], env, cwd, keep)


def raw_antigravity(env, cwd, keep=None):
    return raw_gemini_acp([AGY, "acp"], env, cwd, keep)


def raw_gemini(env, cwd, keep=None):
    # Gemini CLI as acpmux's gemini profile runs it (harnesses/gemini.toml).
    # No sign-in: acpmux sends Gemini CLI none (`acp_key_auth::authenticate_params`), which reads
    # the key itself, and its `authenticate` writes settings.json.
    return raw_gemini_acp(["gemini", "--experimental-acp"], env, cwd, keep, sign_in=False)


def raw_gemini_acp(argv, env, cwd, keep=None, sign_in=True):
    """A Gemini-API ACP agent (Antigravity, Gemini CLI) raw: initialize, the bench key's sign-in, session/new."""
    t0 = time.perf_counter()
    p = spawn(argv, env, cwd)
    io = Lines(p.stdout, p.stdin, approve=True)
    try:
        io.send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                 "params": {"protocolVersion": 1, "clientCapabilities": {}}})
        io.wait(lambda m: m.get("id") == 1)
        # Antigravity answers session/new with "Authentication required" until a sign-in: the bench
        # key (GEMINI_API_KEY), as acpmux's start authenticates it.
        if sign_in:
            io.send({"jsonrpc": "2.0", "id": 2, "method": "authenticate", "params": {"methodId": "gemini-api-key"}})
            _, m, _ = io.wait(lambda m: m.get("id") == 2 and "method" not in m)
            if "error" in m:
                raise RuntimeError(f"authenticate: {m['error']}")
        io.send({"jsonrpc": "2.0", "id": 3, "method": "session/new", "params": {"cwd": cwd, "mcpServers": []}})
        t_ready, m, i = io.wait(lambda m: m.get("id") == 3)
        if "error" in m:
            raise RuntimeError(f"session/new: {m['error']}")
        sid = m["result"]["sessionId"]
        out = {"ready": ms(t0, t_ready)}
        _, tf, te, i = acp_turn(io, i, 4, sid, "Reply with ok.")
        out["first"], out["end"] = ms(t0, tf), ms(t0, te)
        if keep is not None:
            keep.append(p)
            return out
        ts, tf, te, i = acp_turn(io, i, 5, sid, "Again: reply with ok.")
        out["warm_first"], out["warm_end"] = ms(ts, tf), ms(ts, te)
        ts, tf, te, i = acp_turn(io, i, 6, sid, tool_turn_prompt(), first="any")
        out["tool_end"] = ms(ts, te)
        return out
    finally:
        # --mode procs keeps the harness open after its first turn (`keep`) and stops it itself.
        if keep is None or p not in keep:
            stop(p)


# Antigravity's CLI: `agy` on PATH, or ACPMUX_BENCH_AGY (its installer may put it outside PATH).
AGY = os.environ.get("ACPMUX_BENCH_AGY") or "agy"
if os.environ.get("ACPMUX_BENCH_AGY"):
    # Raw children change cwd to their scratch folder; resolve the override here,
    # before either side starts, so both launch the same executable.
    AGY = os.path.abspath(shutil.which(AGY) or AGY)

RAW = {"claude": raw_claude, "codex": raw_codex, "opencode": raw_opencode, "antigravity": raw_antigravity,
       "gemini": raw_gemini, "pi": raw_pi}

# ---------------------------------------------------------------- acpmux driver


class Daemon:
    def __init__(self, binary, env, home, extra_env=None):
        self.home = home
        self.sock_path = os.path.join(home, "acpmux.sock")
        denv = dict(env, ACPMUX_HOME=home, ACPMUX_SOCKET=self.sock_path, **(extra_env or {}))
        self.log = open(os.path.join(home, "daemon.log"), "wb")
        # The person key, as the app gives it (hub/person.rs): a pooled Claude Code goes only to a
        # chat the person made (lifecycle.rs `shaped`, host_level::made_for_a_person), so a bench
        # connection that never proves it is the person never takes one.
        self.key = os.urandom(32).hex()
        rd, wr = os.pipe()
        os.write(wr, (self.key + "\n").encode())
        os.close(wr)
        # `--daemon-env ACPMUX_BENCH_DAEMON_LOG=FILTER` (acpmux-overhead.sh daemon_env=): the daemon's
        # --log filter, e.g. info,acpmux::hub::pool=debug, so its pool lines say why a start was cold.
        argv = [binary, "daemon", "run", "--person-key-fd", str(rd)]
        if denv.get("ACPMUX_BENCH_DAEMON_LOG"):
            argv += ["--log", denv["ACPMUX_BENCH_DAEMON_LOG"]]
        self.p = subprocess.Popen(argv, env=denv,
                                  stdout=self.log, stderr=self.log, stdin=subprocess.DEVNULL, pass_fds=(rd,))
        os.close(rd)
        deadline = time.monotonic() + 30
        while not os.path.exists(self.sock_path):
            if self.p.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError(f"acpmux daemon did not start; see {home}/daemon.log")
            time.sleep(0.02)
        s = socket.socket(socket.AF_UNIX)
        s.connect(self.sock_path)
        self.s = s
        self.io = Lines(s.makefile("rb"), SockFile(s))
        self.next = 100
        _, init = self.request("initialize", {"protocolVersion": 1})
        ch = init["_meta"]["acpmux"]["personChallenge"]
        msg = b"acpmux-person-v1\0unix\0" + ch["nonce"].encode() + b"\0" + ch["connection"].encode()
        proof = hmac.new(bytes.fromhex(self.key), msg, hashlib.sha256).hexdigest()
        self.request("_acpmux/person_prove", {"proof": proof}, timeout=30)

    def request(self, method, params, timeout=60.0):
        self.next += 1
        rid = self.next
        start = self.io.mark()
        self.io.send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        t, m, _ = self.io.wait(lambda m: m.get("id") == rid, timeout, start)
        if "error" in m:
            raise RuntimeError(f"{method}: {m['error']}")
        return t, m["result"]

    def close(self):
        try:
            self.s.close()
        except OSError:
            pass
        self.p.terminate()
        try:
            self.p.wait(10)
        except subprocess.TimeoutExpired:
            self.p.kill()


def via_acpmux(daemon: Daemon, harness, cwd):
    t0 = time.perf_counter()
    t_ready, r = daemon.request("session/new", {"cwd": cwd, "mcpServers": [],
                                                 "_meta": {"acpmux": {"harness": harness, "policy": "approve-all",
                                                                      **model_meta(harness)}}})
    sid = r["sessionId"]
    out = {"ready": ms(t0, t_ready)}
    # How session/new got its agent (`create_marks.rs`): `startPool` names a warm pooled agent
    # it took (a spare, a hint), `startPoolWhy` the pool rule a cold start failed. The parity
    # gate's cold-start delta reads differently with and without the spare, so each row says.
    marks = ((r.get("_meta") or {}).get("acpmux") or {}) if isinstance(r, dict) else {}
    # acpmux answers `startPool: "cold"` (or `unshaped`) with its why beside it, so the why is
    # read whenever the start was not warm, never only when `startPool` is missing.
    pool = marks.get("startPool") or "cold"
    out["start_pool"] = f"{pool}:{marks.get('startPoolWhy') or '-'}" if pool in ("cold", "unshaped") else pool
    io = daemon.io
    try:
        daemon.next += 1
        _, tf, te, _ = acp_turn(io, io.mark(), daemon.next, sid, "Reply with ok.")
        out["first"], out["end"] = ms(t0, tf), ms(t0, te)
        daemon.next += 1
        ts, tf, te, _ = acp_turn(io, io.mark(), daemon.next, sid, "Again: reply with ok.")
        out["warm_first"], out["warm_end"] = ms(ts, tf), ms(ts, te)
        daemon.next += 1
        ts, tf, te, _ = acp_turn(io, io.mark(), daemon.next, sid, tool_turn_prompt(), first="any")
        out["tool_end"] = ms(ts, te)
        return out
    finally:
        try:
            daemon.request("session/close", {"sessionId": sid}, timeout=20)
        except Exception:
            pass


def pool_entries(daemon: Daemon, cwd=None):
    _, status = daemon.request("_acpmux/status", {})
    pool = status.get("pool") or {}
    entries = [e for e in pool.get("entries", []) if cwd is None or e.get("cwd") == cwd]
    return entries, pool.get("rssBytes", 0)


def via_acpmux_enter(daemon: Daemon, harness, cwd, prewarm):
    """One new chat's Enter in `cwd`, after the typing hint when `prewarm`."""
    out = {}
    if prewarm:
        t0 = time.perf_counter()
        _, r = daemon.request("_acpmux/prewarm", {"harness": harness, "cwd": cwd, "wait": True}, timeout=180)
        out["warm_start"] = ms(t0, time.perf_counter())
        entries, _ = pool_entries(daemon, cwd)
        if not any(e.get("state") == "ready" for e in entries):
            raise RuntimeError(f"the hint pooled nothing: {r}")
    # Enter: the pane's session/new for a new chat names the harness and the folder only.
    t0 = time.perf_counter()
    t_ready, r = daemon.request("session/new", {"cwd": cwd, "mcpServers": [],
                                                 "_meta": {"acpmux": {"harness": harness}}}, timeout=180)
    sid = r["sessionId"]
    out["ready"] = ms(t0, t_ready)
    if prewarm:
        entries, _ = pool_entries(daemon, cwd)
        out["pool_hit"] = 0 if any(e.get("state") == "ready" for e in entries) else 1
    io = daemon.io
    try:
        daemon.next += 1
        _, tf, te, _ = acp_turn(io, io.mark(), daemon.next, sid, "Reply with ok.")
        out["first"], out["end"] = ms(t0, tf), ms(t0, te)
        return out
    finally:
        try:
            daemon.request("session/close", {"sessionId": sid}, timeout=20)
        except Exception:
            pass


def abandoned_cost(daemon: Daemon, harness, scratch, folders=5):
    """Typing in `folders` new chats in different folders, sending none: what stays warm."""
    for i in range(folders):
        cwd = os.path.realpath(os.path.join(scratch, f"abandon-{harness}-{i}"))
        os.makedirs(cwd, exist_ok=True)
        daemon.request("_acpmux/prewarm", {"harness": harness, "cwd": cwd, "wait": True}, timeout=180)
    rss = 0
    deadline = time.monotonic() + 5
    while True:
        entries, rss = pool_entries(daemon)
        ready = [e for e in entries if e.get("harness") == harness and e.get("state") == "ready"]
        if rss or time.monotonic() > deadline:
            break
        time.sleep(0.2)
    return {"abandoned_ready": len(ready), "abandoned_rss_mb": round(rss / (1 << 20), 1)}


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_PAGE_KIB = os.sysconf("SC_PAGESIZE") // 1024 if hasattr(os, "sysconf") else 4


def _linux_proc_table(proc: str = "/proc") -> dict[int, tuple[int, int]]:
    rows: dict[int, tuple[int, int]] = {}
    try:
        with os.scandir(proc) as it:
            for entry in it:
                name = entry.name
                if not name.isdigit():
                    continue
                try:
                    with open(f"{proc}/{name}/stat", "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                rparen = raw.rfind(b")")
                if rparen < 0:
                    continue
                fields = raw[rparen + 2:].split()
                if len(fields) < 22:
                    continue
                try:
                    ppid = int(fields[1])
                    rss = int(fields[21]) * _PAGE_KIB
                except ValueError:
                    continue
                rows[int(name)] = (ppid, rss)
    except OSError:
        return {}
    return rows


def _linux_alive(pid: int, proc: str = "/proc") -> bool:
    try:
        with open(f"{proc}/{pid}/stat", "rb") as fh:
            raw = fh.read()
    except OSError:
        return False
    rparen = raw.rfind(b")")
    if rparen < 0:
        return False
    rest = raw[rparen + 2:].lstrip()
    return bool(rest) and not rest.startswith(b"Z")


def proc_table():
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_proc_table()
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,rss="], capture_output=True, text=True, timeout=10).stdout
    rows = {}
    for line in out.splitlines():
        f = line.split()
        if len(f) == 3 and all(x.isdigit() for x in f):
            rows[int(f[0])] = (int(f[1]), int(f[2]))
    return rows


def agent_procs(home, session):
    """The pids of `session`'s agent: its host (`hosts/<id>.json`) or the daemon's child, and everything
    under it (the harness and its MCP servers)."""
    rows = proc_table()
    path = os.path.join(home, "hosts", f"{session}.json")
    if not os.path.exists(path):
        # Not hosted: its harness is the daemon's child, and nothing names which one is this
        # session's. Counted as unknown, never as another session's processes.
        return None, 0
    rec = json.load(open(path))
    roots = [p for p in (rec.get("host_pid"), rec.get("harness_pid")) if p]
    tree = list(dict.fromkeys(roots))
    i = 0
    while i < len(tree):
        tree.extend(pid for pid, (ppid, _) in rows.items() if ppid == tree[i] and pid not in tree)
        i += 1
    return [p for p in tree if p in rows], sum(rows[p][1] for p in tree if p in rows)


def alive(pid):
    if sys.platform == "linux" and subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        return _linux_alive(int(pid))
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True, timeout=10).stdout.strip()
    return bool(out) and not out.startswith("Z")


def hibernate_main(args, daemon: Daemon, scratch):
    results = {}
    chats = []
    for h in args.harness.split(","):
        for k in range(args.n):
            cwd = os.path.realpath(os.path.join(scratch, f"hib-{h}-{k}"))
            os.makedirs(cwd, exist_ok=True)
            _, r = daemon.request("session/new", {"cwd": cwd, "mcpServers": [],
                                                   "_meta": {"acpmux": {"harness": h, "policy": "approve-all",
                                                                        **model_meta(h)}}}, timeout=180)
            sid = r["sessionId"]
            daemon.next += 1
            acp_turn(daemon.io, daemon.io.mark(), daemon.next, sid, "Reply with ok.")
            pids, rss = agent_procs(daemon.home, sid)
            chats.append({"harness": h, "sid": sid, "pids": pids or [], "procs": None if pids is None else len(pids),
                          "rss_mb": round(rss / 1024, 1),
                          "typed": k % 2})
    print(f"hibernate: {len(chats)} chats idle for {args.idle_wait} s", file=sys.stderr, flush=True)
    # sleep-ok: the measured idle period; what is left alive after --idle-wait s is the result.
    time.sleep(args.idle_wait)
    for c in chats:
        pids = c.pop("pids")
        c["left"] = sum(1 for p in pids if alive(p)) if c["procs"] is not None else None
    for c in chats:
        if c["typed"]:
            daemon.request("_acpmux/typing", {"sessionId": c["sid"], "on": True})
            time.sleep(1.0)
        daemon.next += 1
        ts, tf, _, _ = acp_turn(daemon.io, daemon.io.mark(), daemon.next, c["sid"], "Again: reply with ok.")
        c["first"] = ms(ts, tf)
        daemon.next += 1
        ts, tf, _, _ = acp_turn(daemon.io, daemon.io.mark(), daemon.next, c["sid"], "Once more: reply with ok.")
        c["warm_first"] = ms(ts, tf)
    for h in args.harness.split(","):
        rows = [c for c in chats if c["harness"] == h]
        results[h] = {"runs": rows}
    log = open(os.path.join(daemon.home, "daemon.log"), errors="replace").read()
    # The hibernations and wakes, and why an idle harness stayed up (`idle_census.rs` `note_refusal`):
    # with no hibernation, the refusal names the process that kept it.
    marks = ("hibernated", "woke", "wake failed", "idle harness stays up")
    results["_log"] = [line for line in log.splitlines() if any(m in line for m in marks)][-40:]
    results["_meta"] = {"label": args.label, "acpmux": args.acpmux, "n": args.n, "mode": "hibernate",
                        "idle_wait": args.idle_wait, "host": socket.gethostname(), "load": os.getloadavg()}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)
    lines = [f"### {args.label or 'run'} hibernate ({socket.gethostname()}, n={args.n}, idle {args.idle_wait} s, "
             f"load {os.getloadavg()[0]:.1f})", "",
             "| harness | typed first | agent procs after the turn | RSS MB | still running after idle | "
             "next prompt to first text (ms) | awake prompt to first text (ms) |", "|---|---|---|---|---|---|---|"]
    for c in chats:
        lines.append(f"| {c['harness']} | {'yes' if c['typed'] else 'no'} | {c['procs']} | {c['rss_mb']} | {c['left']} | "
                     f"{c['first']} | {c['warm_first']} |")
    text = "\n".join(lines) + "\n"
    print(text)
    for line in results["_log"]:
        print("LOG " + line)
    if args.md:
        with open(args.md, "a") as f:
            f.write(text + "\n")


# ---------------------------------------------------------------- --mode procs

PROCS_IDLE_S = 10.0  # the idle window CPU is read over, with every chat open and quiet
PROCS_CLEANUP_S = 10.0  # how long after a close a process still running counts as left behind


def cpu_seconds(text):
    """`ps -o time=` as seconds: Linux `[dd-]hh:mm:ss`, macOS `mm:ss.ff` or `hh:mm:ss.ff`."""
    days = 0
    if "-" in text:
        d, text = text.split("-", 1)
        days = int(d)
    total = 0.0
    for part in text.split(":"):
        total = total * 60 + float(part)
    return days * 86400 + total


def proc_rows():
    """Every process: pid -> (ppid, rss KB, cpu seconds, argv text)."""
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid=,rss=,time=,args="], capture_output=True, text=True).stdout
    rows = {}
    for line in out.splitlines():
        f = line.split(None, 4)
        if len(f) >= 4 and f[0].isdigit() and f[1].isdigit() and f[2].isdigit():
            try:
                rows[int(f[0])] = (int(f[1]), int(f[2]), cpu_seconds(f[3]), f[4] if len(f) > 4 else "")
            except ValueError:
                continue
    return rows


def tree(rows, roots):
    pids = [p for p in dict.fromkeys(roots) if p in rows]
    i = 0
    while i < len(pids):
        pids.extend(pid for pid, r in rows.items() if r[0] == pids[i] and pid not in pids)
        i += 1
    return pids


def kind(args):
    """A process's kind, from its argv: the program's name and, for a runtime or a multi-tool binary
    (node, python, cmux, acpmux, codex), its script or subcommand."""
    words = args.split()
    if not words:
        return "?"
    name = os.path.basename(words[0])
    rest = [w for w in words[1:] if not w.startswith("-")]
    if name.startswith(("node", "python", "bun", "deno")) and rest:
        return f"{name} {os.path.basename(rest[0])}"
    if name in ("cmux", "cmux-tui") and rest:
        return f"{name} {' '.join(rest[:2])}"
    if name in ("acpmux", "codex") and rest and words[1] == rest[0]:
        # The subcommand only: a flag's value (`codex -m MODEL`) is no kind.
        return f"{name} {rest[0]}"
    return name


def tree_cost(rows, pids):
    kinds: dict[str, int] = {}
    kinds_mb: dict[str, float] = {}
    for p in pids:
        k = kind(rows[p][3])
        kinds[k] = kinds.get(k, 0) + 1
        kinds_mb[k] = round(kinds_mb.get(k, 0.0) + rows[p][1] / 1024, 1)
    return {"procs": len(pids), "rss_mb": round(sum(rows[p][1] for p in pids) / 1024, 1), "kinds": kinds,
            "kinds_mb": kinds_mb}


def idle_cpu(groups):
    """CPU % of each group of pids over PROCS_IDLE_S with nothing sent: what an open, quiet chat costs."""
    a = proc_rows()
    # sleep-ok: the measured idle window; the CPU the open chats spend in it is the result.
    time.sleep(PROCS_IDLE_S)
    b = proc_rows()
    out = []
    for pids in groups:
        used = sum(b[p][2] - a[p][2] for p in pids if p in a and p in b)
        out.append(round(100.0 * used / PROCS_IDLE_S, 2))
    return out


def left_after(pids, marker):
    """Processes still running PROCS_CLEANUP_S after a close: those of `pids` still alive, plus any
    whose argv names `marker` (the scratch dir: a child that left the tree when its parent exited)."""
    deadline = time.monotonic() + PROCS_CLEANUP_S
    while True:
        rows = proc_rows()
        left = [p for p in pids if p in rows and alive(p)]
        left += [p for p, r in rows.items() if marker in r[3] and p not in left and p != os.getpid()]
        if not left or time.monotonic() > deadline:
            return [{"pid": p, "kind": kind(rows[p][3]) if p in rows else "?"} for p in left]
        time.sleep(0.25)


def procs_side_raw(h, env, scratch, n):
    keep: list = []
    for k in range(n):
        cwd = os.path.realpath(os.path.join(scratch, f"procs-raw-{h}-{k}"))
        os.makedirs(cwd, exist_ok=True)
        RAW[h](env, cwd, keep=keep)
    rows = proc_rows()
    chats = [tree(rows, [p.pid]) for p in keep]
    cpu = idle_cpu(chats)
    rows = proc_rows()
    per = []
    for pids, c in zip(chats, cpu):
        cost = tree_cost(rows, [p for p in pids if p in rows])
        root = pids[0] if pids and pids[0] in rows else None
        cost["harness_rss_mb"] = round(rows[root][1] / 1024, 1) if root else None
        cost["idle_cpu_pct"] = c
        per.append(cost)
    every = [p for pids in chats for p in pids]
    for p in keep:
        stop(p)
    return {"chats": per, "shared": None, "left": left_after(every, f"procs-raw-{h}-")}


def procs_side_acpmux(h, daemon: Daemon, scratch, n):
    sids = []
    for k in range(n):
        cwd = os.path.realpath(os.path.join(scratch, f"procs-acpmux-{h}-{k}"))
        os.makedirs(cwd, exist_ok=True)
        _, r = daemon.request("session/new", {"cwd": cwd, "mcpServers": [],
                                               "_meta": {"acpmux": {"harness": h, "policy": "approve-all",
                                                                    **model_meta(h)}}}, timeout=180)
        sid = r["sessionId"]
        daemon.next += 1
        acp_turn(daemon.io, daemon.io.mark(), daemon.next, sid, "Reply with ok.")
        sids.append(sid)
    rows = proc_rows()
    chats = []
    for sid in sids:
        pids, _ = agent_procs(daemon.home, sid)
        chats.append(pids or [])
    # The daemon itself and every process under it that is no chat's: what all chats share.
    owned = {p for pids in chats for p in pids}
    shared = [p for p in tree(rows, [daemon.p.pid]) if p not in owned]
    cpu = idle_cpu(chats + [shared])
    rows = proc_rows()
    per = []
    for sid, pids, c in zip(sids, chats, cpu):
        cost = tree_cost(rows, [p for p in pids if p in rows])
        rec = json.load(open(os.path.join(daemon.home, "hosts", f"{sid}.json"))) if pids else {}
        hp = rec.get("harness_pid")
        cost["harness_rss_mb"] = round(rows[hp][1] / 1024, 1) if hp in rows else None
        cost["idle_cpu_pct"] = c
        per.append(cost)
    shared_cost = tree_cost(rows, [p for p in shared if p in rows])
    shared_cost["idle_cpu_pct"] = cpu[-1]
    for sid in sids:
        try:
            daemon.request("session/close", {"sessionId": sid}, timeout=20)
        except Exception as e:  # noqa: BLE001: a close that fails shows up as processes left
            print(f"{h} close {sid}: {e}", file=sys.stderr)
    return {"chats": per, "shared": shared_cost, "left": left_after(sorted(owned), f"procs-acpmux-{h}-")}


def med(xs):
    xs = [x for x in xs if x is not None]
    return round(statistics.median(xs), 1) if xs else None


def procs_main(args, daemon: Daemon, env, scratch):
    """Processes, memory and idle CPU per open chat: each harness alone (the way it runs in a terminal
    or under its own app) beside the same harness through acpmux, and what each leaves running after
    its chat closes. The floor is the harness's own process and nothing else per chat: the program
    the person asked for, with every helper either inside an existing process or shared by all chats."""
    results = {}
    lines = [f"### {args.label or 'run'} procs ({socket.gethostname()}, {args.n} open chats each, "
             f"idle {PROCS_IDLE_S:.0f} s, load {os.getloadavg()[0]:.1f})", "",
             "| harness | side | procs per chat | RSS MB per chat | harness process MB | idle CPU % per chat | "
             "shared procs | shared RSS MB | machine RSS MB at n | left after close | kinds per chat |",
             "|---|---|---|---|---|---|---|---|---|---|---|"]
    for h in args.harness.split(","):
        sides = {}
        for side, fn in (("raw", lambda: procs_side_raw(h, env, scratch, args.n)),
                         ("acpmux", lambda: procs_side_acpmux(h, daemon, scratch, args.n))):
            try:
                sides[side] = fn()
            except Exception as e:  # noqa: BLE001: a bench reports and goes on
                sides[side] = {"error": str(e)}
                print(f"{h} {side}: {e}", file=sys.stderr)
        floor = None
        if "chats" in sides.get("raw", {}):
            hm = med([c["harness_rss_mb"] for c in sides["raw"]["chats"]])
            floor = {"procs": 1, "rss_mb": hm, "harness_rss_mb": hm, "idle_cpu_pct": 0.0,
                     "machine_rss_mb": round(hm * args.n, 1) if hm is not None else None}
        sides["floor"] = floor
        results[h] = sides
        for side in ("floor", "raw", "acpmux"):
            s = sides.get(side)
            if s is None:
                continue
            if "error" in s:
                lines.append(f"| {h} | {side} | error: {s['error'][:120]} | | | | | | | | |")
                continue
            if side == "floor":
                lines.append(f"| {h} | floor | 1 | {s['rss_mb']} | {s['harness_rss_mb']} | 0 | 0 | 0 | "
                             f"{s['machine_rss_mb']} | 0 | harness only |")
                continue
            chats = s["chats"]
            procs, rss = med([c["procs"] for c in chats]), med([c["rss_mb"] for c in chats])
            hm, cpu = med([c["harness_rss_mb"] for c in chats]), med([c["idle_cpu_pct"] for c in chats])
            sh = s["shared"] or {"procs": 0, "rss_mb": 0.0, "kinds": {}, "kinds_mb": {}}
            machine = round(sum(c["rss_mb"] for c in chats) + sh["rss_mb"], 1)
            s["machine_rss_mb"] = machine
            kinds, kinds_mb = {}, {}
            for c in chats:
                for k, v in c["kinds"].items():
                    kinds[k] = kinds.get(k, 0) + v
                    kinds_mb[k] = kinds_mb.get(k, 0.0) + c["kinds_mb"][k]
            # Per chat: how many of each program and their MB, the biggest first.
            ktext = ", ".join(f"{k} {kinds[k] / len(chats):g} ({kinds_mb[k] / len(chats):.0f} MB)"
                              for k in sorted(kinds, key=lambda k: -kinds_mb[k])) if chats else ""
            if sh["kinds"]:
                ktext += "; shared: " + ", ".join(f"{k} {v} ({sh['kinds_mb'][k]:.0f} MB)"
                                                  for k, v in sorted(sh["kinds"].items(), key=lambda kv: -sh["kinds_mb"][kv[0]]))
            left = ", ".join(sorted({x["kind"] for x in s["left"]})) or "0"
            lines.append(f"| {h} | {side} | {procs} | {rss} | {hm} | {cpu} | {sh['procs']} | {sh['rss_mb']} | {machine} | "
                         f"{len(s['left'])} ({left}) | {ktext} |")
            print("PROCS-ROW " + json.dumps({"harness": h, "side": side, "n": args.n, "procs_per_chat": procs,
                                              "rss_mb_per_chat": rss, "harness_rss_mb": hm, "idle_cpu_pct": cpu,
                                              "shared_procs": sh["procs"], "shared_rss_mb": sh["rss_mb"],
                                              "machine_rss_mb": machine, "left": len(s["left"]),
                                              "kinds": kinds, "kinds_mb": {k: round(v, 1) for k, v in kinds_mb.items()},
                                              "shared_kinds_mb": sh.get("kinds_mb", {})}), flush=True)
        if floor and "machine_rss_mb" in sides.get("acpmux", {}) and floor["machine_rss_mb"] is not None:
            print("PROCS-GAP " + json.dumps({"harness": h, "n": args.n,
                                              "acpmux_over_floor_mb": round(sides["acpmux"]["machine_rss_mb"] - floor["machine_rss_mb"], 1),
                                              "raw_over_floor_mb": round(sides["raw"]["machine_rss_mb"] - floor["machine_rss_mb"], 1)}),
                  flush=True)
    results["_meta"] = {"label": args.label, "acpmux": args.acpmux, "n": args.n, "mode": "procs",
                        "idle_s": PROCS_IDLE_S, "cleanup_s": PROCS_CLEANUP_S,
                        "host": socket.gethostname(), "load": os.getloadavg()}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)
    text = "\n".join(lines) + "\n"
    print(text)
    if args.md:
        with open(args.md, "a") as f:
            f.write(text + "\n")
    bad = [h for h, s in results.items() if not h.startswith("_") and any("error" in (s.get(x) or {}) for x in ("raw", "acpmux"))]
    return 1 if bad else 0


# ---------------------------------------------------------------- main

PREWARM_METRICS = ["ready", "first", "end", "warm_start", "pool_hit"]
METRICS = ["ready", "first", "end", "warm_first", "warm_end", "tool_rt", "tool_end", "tool_calls", "tool_nice",
           "tool_pri", "requests", "request_kb", "request_kb_each", "request_ktok"]


def pct(xs, q):
    xs = sorted(xs)
    if not xs:
        return None
    k = (len(xs) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(xs) - 1)
    return round(xs[lo] + (xs[hi] - xs[lo]) * (k - lo), 1)


def env_for(stand_url, scratch):
    env = dict(os.environ)
    for k in list(env):
        # CLAUDECODE (this script run from a Claude Code session) makes acpmux drop the
        # stand-in's ANTHROPIC_* keys for its children (config::scrub_nested_claude_env).
        if k.startswith(("ANTHROPIC_", "OPENAI_", "CLAUDE_CODE_", "CMUX_", "ACPMUX_", "CODEX_", "GEMINI_", "GOOGLE_")) or k == "CLAUDECODE":
            env.pop(k)
    codex_home = os.path.join(scratch, "codex-home")
    os.makedirs(codex_home, exist_ok=True)
    with open(os.path.join(codex_home, "config.toml"), "w") as f:
        f.write(f'''model = "{MODELS['codex']}"
model_provider = "bench"
approval_policy = "never"
sandbox_mode = "read-only"
[model_providers.bench]
name = "bench"
base_url = "{stand_url}/v1"
wire_api = "responses"
env_key = "BENCH_API_KEY"
''')
    oc = os.path.join(scratch, "opencode.json")
    with open(oc, "w") as f:
        json.dump({"$schema": "https://opencode.ai/config.json", "model": "bench/m", "small_model": "bench/m",
                   "autoupdate": False, "share": "disabled",
                   "provider": {"bench": {"npm": "@ai-sdk/openai-compatible", "name": "bench",
                                          "options": {"baseURL": f"{stand_url}/v1", "apiKey": "x"},
                                          "models": {"m": {"name": "m"}}}}}, f)
    # A scratch HOME: the person's own ~/.acpx, ~/.config/cmux and logins stay out of both sides.
    home = os.path.join(scratch, "home")
    os.makedirs(home, exist_ok=True)
    # pi: the stand-in as its one provider (OpenAI chat completions), its default model.
    pi_agent = os.path.join(home, ".pi", "agent")
    os.makedirs(pi_agent, exist_ok=True)
    with open(os.path.join(pi_agent, "models.json"), "w") as f:
        json.dump({"providers": {"bench": {"baseUrl": f"{stand_url}/v1", "api": "openai-completions", "apiKey": "x",
                                           "models": [{"id": "m", "name": "m", "reasoning": False, "input": ["text"],
                                                       "contextWindow": 200000, "maxTokens": 8192,
                                                       "cost": {"input": 0, "output": 0, "cacheRead": 0,
                                                                "cacheWrite": 0}}]}}}, f)
    with open(os.path.join(pi_agent, "settings.json"), "w") as f:
        json.dump({"defaultProvider": "bench", "defaultModel": "m", "quietStartup": True}, f)
    env["HOME"] = home
    if os.environ.get("ACPMUX_BENCH_AGY"):
        # Discovery launches `agy` on the daemon side. Pin it to the same override the
        # raw side uses, even if another installation already appears on PATH.
        agy = shutil.which(AGY)
        if not agy:
            raise RuntimeError(f"ACPMUX_BENCH_AGY is not executable: {AGY}")
        bench_bin = os.path.join(scratch, "bin")
        os.makedirs(bench_bin, exist_ok=True)
        os.symlink(os.path.abspath(agy), os.path.join(bench_bin, "agy"))
        env["PATH"] = bench_bin + os.pathsep + env.get("PATH", os.defpath)
    claude_dir = os.path.join(scratch, "claude-config")
    os.makedirs(claude_dir, exist_ok=True)
    env.update({
        "ANTHROPIC_BASE_URL": stand_url, "ANTHROPIC_API_KEY": "sk-ant-bench-placeholder",
        "CLAUDE_CONFIG_DIR": claude_dir, "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1",
        "DISABLE_ERROR_REPORTING": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "ANTHROPIC_MODEL": "claude-bench", "ANTHROPIC_SMALL_FAST_MODEL": "claude-bench",
        "CODEX_HOME": codex_home, "BENCH_API_KEY": "x",
        # Antigravity: Gemini's API, on the stand-in, with a bench key.
        "GEMINI_API_KEY": "bench", "GOOGLE_GEMINI_BASE_URL": stand_url,
        "OPENCODE_CONFIG": oc, "OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_LSP_DOWNLOAD": "1",
        "XDG_CONFIG_HOME": os.path.join(scratch, "xdg-config"),
        "XDG_DATA_HOME": os.path.join(scratch, "xdg-data"), "XDG_STATE_HOME": os.path.join(scratch, "xdg-state"),
    })
    return env


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--acpmux", required=True)
    ap.add_argument("--harness", default="claude,codex,opencode")
    ap.add_argument("-n", type=int, default=20)
    ap.add_argument("--warmup", type=int, default=2)
    ap.add_argument("--mode", choices=["overhead", "prewarm", "hibernate", "build-turn", "procs"], default="overhead")
    ap.add_argument("--tool-calls", type=int, default=5,
                    help="shell calls in a row in each run's tool turn (tool_rt: their median round trip)")
    ap.add_argument("--build-cmd", help="--mode build-turn: the shell command the turn's Bash call runs")
    ap.add_argument("--idle-wait", type=int, default=135, help="--mode hibernate: seconds the chats sit idle")
    ap.add_argument("--json")
    ap.add_argument("--md")
    ap.add_argument("--label", default="")
    ap.add_argument("--daemon-env", action="append", default=[], metavar="NAME=VALUE",
                    help="an environment variable for the acpmux daemon (repeatable)")
    ap.add_argument("--no-agent-tools", action="store_true",
                    help="run the daemon with ACPMUX_AGENT_TOOLS=0: no cmux MCP servers or skills, "
                         "so the numbers are acpmux's plumbing alone")
    args = ap.parse_args()

    stand = StandIn()
    stand.tool_calls = max(1, args.tool_calls)
    threading.Thread(target=stand.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{stand.server_address[1]}"
    # The daemon's socket lives in the scratch dir; a unix socket path has about 104 bytes, and a long
    # TMPDIR (an agent's per-session one) would push it over, when the daemon listens elsewhere.
    scratch = tempfile.mkdtemp(prefix="acpmux-bench-", dir="/tmp" if len(tempfile.gettempdir()) > 40 else None)
    cwd = os.path.join(scratch, "work")
    os.makedirs(cwd)
    env = env_for(url, scratch)
    home = os.path.join(scratch, "acpmux-home")
    os.makedirs(home)
    # The daemon refuses a home another user can write; a umask of 002 would make it 775.
    os.chmod(home, 0o700)
    extra = dict(kv.split("=", 1) for kv in args.daemon_env)
    if args.no_agent_tools:
        extra["ACPMUX_AGENT_TOOLS"] = "0"
    daemon = Daemon(os.path.abspath(args.acpmux), env, home, extra)
    if args.mode == "build-turn":
        try:
            return build_turn_main(args, daemon, stand, scratch)
        finally:
            daemon.close()
            shutil.rmtree(scratch, ignore_errors=True)
    if args.mode == "procs":
        try:
            return procs_main(args, daemon, env, scratch)
        finally:
            daemon.close()
            shutil.rmtree(scratch, ignore_errors=True)
    if args.mode in ("prewarm", "hibernate"):
        try:
            return (prewarm_main if args.mode == "prewarm" else hibernate_main)(args, daemon, scratch)
        finally:
            daemon.close()
            if os.environ.get("BENCH_KEEP_LOG"):
                shutil.copy(os.path.join(home, "daemon.log"), os.environ["BENCH_KEEP_LOG"])
            shutil.rmtree(scratch, ignore_errors=True)
    results = {}
    try:
        for h in args.harness.split(","):
            rows = {"raw": [], "acpmux": [], "errors": []}
            prev_side = None
            for k in range(args.warmup + args.n):
                # Alternate the order so neither side always runs second.
                order = [("raw", lambda: RAW[h](env, cwd)), ("acpmux", lambda: via_acpmux(daemon, h, cwd))]
                if k % 2:
                    order.reverse()
                for side, fn in order:
                    n0, b0 = stand.counts()
                    t0, p0 = len(stand.tool_rts), len(stand.tool_prios)
                    try:
                        r = fn()
                        n1, b1 = stand.counts()
                        # The tool turn's round trip, as the stand-in timed it (None: no call came back).
                        rts = stand.tool_rts[t0:]
                        r["tool_rt"] = round(statistics.median(rts), 1) if rts else None
                        r["tool_calls"] = len(rts)
                        # The lowest priority any of its calls ran at: the highest nice, the lowest pri.
                        nices = [p[0] for p in stand.tool_prios[p0:] if p[0] is not None]
                        pris = [p[1] for p in stand.tool_prios[p0:] if p[1] is not None]
                        r["tool_nice"] = max(nices) if nices else None
                        r["tool_pri"] = min(pris) if pris else None
                        # Model requests and KB this run sent (the turn, and any side request
                        # such as a title, made before the run ended).
                        r["requests"], r["request_kb"] = n1 - n0, round((b1 - b0) / 1024, 1)
                        # KB per model request: what acpmux adds to each one (cmux tools, guidance),
                        # independent of how many requests the run's turns make. request_kb sums
                        # the run, so it grows with tool_calls (5 since #66544) at the same
                        # per-request cost; the parity gate reads this one (cmux#65869).
                        r["request_kb_each"] = round((b1 - b0) / 1024 / (n1 - n0), 1) if n1 > n0 else None
                        # Input tokens sent, estimated at 4 bytes per token of request JSON.
                        r["request_ktok"] = round((b1 - b0) / 4000, 1)
                    except Exception as e:  # noqa: BLE001: a bench reports and goes on
                        rows["errors"].append(f"{side} run {k}: {e}")
                        print(f"{h} {side} run {k}: {e}", file=sys.stderr)
                        continue
                    # Which side ran just before this one: an acpmux start right after an acpmux run
                    # (odd k) is a quick second chat, so the spare its predecessor took may still refill.
                    r["after"] = prev_side
                    prev_side = side
                    if k >= args.warmup:
                        rows[side].append(r)
                print(f"{h} run {k + 1}/{args.warmup + args.n}", file=sys.stderr, flush=True)
            summary = {}
            for side in ("raw", "acpmux"):
                def vals(m):
                    return [r[m] for r in rows[side] if r.get(m) is not None]
                summary[side] = {m: {"p50": pct(vals(m), 0.5), "p95": pct(vals(m), 0.95), "n": len(vals(m))}
                                 for m in METRICS}
            summary["delta_p50"] = {m: (round(summary["acpmux"][m]["p50"] - summary["raw"][m]["p50"], 1)
                                        if summary["raw"][m]["p50"] is not None and summary["acpmux"][m]["p50"] is not None
                                        else None) for m in METRICS}
            summary["errors"] = rows["errors"]
            summary["runs"] = {"raw": rows["raw"], "acpmux": rows["acpmux"]}
            pools = collections.Counter(r.get("start_pool") or "?" for r in rows["acpmux"])
            summary["start_pool"] = dict(pools)
            print(f"ACPMUX-START-POOL {h} " + " ".join(f"{k}={v}" for k, v in sorted(pools.items())), flush=True)
            # Ready p50 per way session/new got its agent, beside raw's: whether the gap is the
            # cold path itself or how often the spare is missed (a quick second chat).
            by = collections.defaultdict(list)
            for r in rows["acpmux"]:
                if r.get("ready") is not None:
                    by[r.get("start_pool") or "?"].append(r["ready"])
            raw_ready = [r["ready"] for r in rows["raw"] if r.get("ready") is not None]
            print(f"ACPMUX-START-POOL-READY {h} raw p50={pct(raw_ready, 0.5)} n={len(raw_ready)} "
                  + " ".join(f"{k} p50={pct(v, 0.5)} n={len(v)}" for k, v in sorted(by.items())), flush=True)
            # Each acpmux start's pool answer by the side that ran before it: a cold start that only
            # follows an acpmux run is the spare's refill, one after a raw run is the cold path itself.
            seq = collections.Counter(f"{r.get('start_pool') or '?'}@after-{r.get('after') or 'none'}"
                                      for r in rows["acpmux"])
            print(f"ACPMUX-START-POOL-AFTER {h} " + " ".join(f"{k}={v}" for k, v in sorted(seq.items())), flush=True)
            results[h] = summary
    finally:
        daemon.close()
        # The daemon's pool, spare and claim lines (the cold starts' why), in the step log itself.
        try:
            with open(os.path.join(home, "daemon.log"), "rb") as f:
                lines = [ln.decode("utf-8", "replace").rstrip() for ln in f]
            pool = [ln for ln in lines if re.search(r"spare|pool|claim|warming", ln, re.I)]
            for ln in pool[-120:]:
                print(f"ACPMUX-POOLLOG {ln[:400]}", flush=True)
        except OSError:
            pass
        if os.environ.get("BENCH_KEEP_LOG"):
            shutil.copy(os.path.join(home, "daemon.log"), os.environ["BENCH_KEEP_LOG"])
    results["_stand_in_hits"] = stand.hits
    results["_meta"] = {"label": args.label, "acpmux": args.acpmux, "n": args.n,
                        "host": socket.gethostname(), "load": os.getloadavg()}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)
    lines = [f"### {args.label or 'run'} ({socket.gethostname()}, n={args.n}, load {os.getloadavg()[0]:.1f})", "",
             "| harness | metric | raw p50 | raw p95 | acpmux p50 | acpmux p95 | acpmux - raw (p50) |",
             "|---|---|---|---|---|---|---|"]
    for h, s in results.items():
        if h.startswith("_"):
            continue
        for m in METRICS:
            lines.append(f"| {h} | {m} | {s['raw'][m]['p50']} | {s['raw'][m]['p95']} | {s['acpmux'][m]['p50']} | "
                         f"{s['acpmux'][m]['p95']} | {s['delta_p50'][m]} |")
    text = "\n".join(lines) + "\n"
    print(text)
    if args.md:
        with open(args.md, "a") as f:
            f.write(text + "\n")
    shutil.rmtree(scratch, ignore_errors=True)


def build_turn_main(args, daemon: Daemon, stand: StandIn, scratch):
    """--mode build-turn: n turns, each in a fresh session, whose one tool call runs the build."""
    stand.build_cmd = args.build_cmd
    rows, errors = [], []
    for k in range(args.warmup + args.n):
        cwd = os.path.join(scratch, f"build-{k}")
        os.makedirs(cwd)
        sid = None
        try:
            _, r = daemon.request("session/new", {"cwd": cwd, "mcpServers": [],
                                                   "_meta": {"acpmux": {"harness": "claude", "policy": "approve-all",
                                                                        "model": MODELS["claude"]}}})
            sid = r["sessionId"]
            io = daemon.io
            daemon.next += 1
            rid, start, seen = daemon.next, io.mark(), len(stand.tool_results)
            ts = time.perf_counter()
            io.send({"jsonrpc": "2.0", "id": rid, "method": "session/prompt",
                     "params": {"sessionId": sid, "prompt": [{"type": "text", "text": BUILD_TURN}]}})
            te, m, _ = io.wait(lambda m: m.get("id") == rid, timeout=1200, start=start)
            if "error" in m:
                raise RuntimeError(f"session/prompt: {m['error']}")
            out = "\n".join(stand.tool_results[seen:])
            row = {"end": ms(ts, te)}
            for key, name in (("pri", "BUILD-PRI"), ("build_s", "BUILD-SECONDS"), ("exit", "BUILD-EXIT")):
                hit = [line.split()[1] for line in out.splitlines() if line.startswith(name + " ") and len(line.split()) > 1]
                row[key] = float(hit[-1]) if hit else None
            if row["exit"] != 0:
                raise RuntimeError(f"the build did not pass: {out[-400:]!r}")
            print(f"build-turn run {k + 1}/{args.warmup + args.n}: {row}", file=sys.stderr, flush=True)
            if k >= args.warmup:
                rows.append(row)
        except Exception as e:  # noqa: BLE001: a bench reports and goes on
            errors.append(f"run {k}: {e}")
            print(f"build-turn run {k}: {e}", file=sys.stderr)
        finally:
            if sid:
                try:
                    daemon.request("session/close", {"sessionId": sid}, timeout=20)
                except Exception:
                    pass
    summary = {m: {"p50": pct([r[m] for r in rows if r[m] is not None], 0.5),
                   "min": min((r[m] for r in rows if r[m] is not None), default=None),
                   "max": max((r[m] for r in rows if r[m] is not None), default=None)} for m in ("end", "build_s", "pri")}
    results = {"claude": {"summary": summary, "runs": rows, "errors": errors},
               "_meta": {"label": args.label, "acpmux": args.acpmux, "n": args.n, "build_cmd": args.build_cmd,
                         "host": socket.gethostname(), "load": os.getloadavg()}}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)
    lines = [f"### build-turn {args.label or 'run'} ({socket.gethostname()}, n={len(rows)}, load {os.getloadavg()[0]:.1f})", "",
             "| metric | p50 | min | max |", "|---|---|---|---|"]
    for m, v in summary.items():
        lines.append(f"| {m} | {v['p50']} | {v['min']} | {v['max']} |")
    text = "\n".join(lines) + "\n"
    print(text)
    if args.md:
        with open(args.md, "a") as f:
            f.write(text + "\n")
    return 1 if errors else 0


def prewarm_main(args, daemon: Daemon, scratch):
    results = {}
    for h in args.harness.split(","):
        rows = {"cold": [], "prewarmed": [], "errors": []}
        for k in range(args.warmup + args.n):
            order = ["cold", "prewarmed"]
            if k % 2:
                order.reverse()
            for side in order:
                # A fresh folder per run: no earlier session or hint there.
                cwd = os.path.realpath(os.path.join(scratch, f"enter-{h}-{side}-{k}"))
                os.makedirs(cwd, exist_ok=True)
                try:
                    r = via_acpmux_enter(daemon, h, cwd, side == "prewarmed")
                except Exception as e:  # noqa: BLE001: a bench reports and goes on
                    rows["errors"].append(f"{side} run {k}: {e}")
                    print(f"{h} {side} run {k}: {e}", file=sys.stderr)
                    continue
                if k >= args.warmup:
                    rows[side].append(r)
            print(f"{h} run {k + 1}/{args.warmup + args.n}", file=sys.stderr, flush=True)
        summary = {side: {m: {"p50": pct([r[m] for r in rows[side] if m in r], 0.5),
                              "p95": pct([r[m] for r in rows[side] if m in r], 0.95),
                              "n": len([r for r in rows[side] if m in r])} for m in PREWARM_METRICS}
                   for side in ("cold", "prewarmed")}
        try:
            summary["abandoned"] = abandoned_cost(daemon, h, scratch)
        except Exception as e:  # noqa: BLE001
            summary["abandoned"] = {"error": str(e)}
        summary["errors"] = rows["errors"]
        summary["runs"] = rows
        results[h] = summary
    results["_meta"] = {"label": args.label, "acpmux": args.acpmux, "n": args.n, "mode": "prewarm",
                        "host": socket.gethostname(), "load": os.getloadavg()}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(results, f, indent=1)
    lines = [f"### {args.label or 'run'} prewarm ({socket.gethostname()}, n={args.n}, load {os.getloadavg()[0]:.1f})",
             "", "| harness | metric | cold p50 | cold p95 | prewarmed p50 | prewarmed p95 |", "|---|---|---|---|---|---|"]
    for h, s in results.items():
        if h.startswith("_"):
            continue
        for m in PREWARM_METRICS:
            lines.append(f"| {h} | {m} | {s['cold'][m]['p50']} | {s['cold'][m]['p95']} | "
                         f"{s['prewarmed'][m]['p50']} | {s['prewarmed'][m]['p95']} |")
        a = s["abandoned"]
        lines.append(f"| {h} | typed in 5 folders, sent none | ready {a.get('abandoned_ready')} | "
                     f"{a.get('abandoned_rss_mb')} MB | {a.get('error', '')} | |")
    text = "\n".join(lines) + "\n"
    print(text)
    if args.md:
        with open(args.md, "a") as f:
            f.write(text + "\n")


if __name__ == "__main__":
    sys.exit(main())
