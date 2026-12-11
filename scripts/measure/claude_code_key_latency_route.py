#!/usr/bin/env python3
"""A stand-in Claude route for scripts/measure/claude-code-key-latency.sh: the Anthropic Messages API on loopback,
with no model behind it and no credential asked, so Claude Code in a terminal and Claude Code under a cmux NEXT chat
both get the same reply at the same pace.

  python3 claude_code_key_latency_route.py --port-file FILE [--seconds 900] [--rate 20] [--log FILE]

POST /v1/messages:
  a request with tools whose last user text holds "keylat-stream"  a reply that streams `--rate` chunks a second
      (a few words each, a line break every 12 chunks, a blank line every 60: paragraphs, as a model writes) for
      `--seconds`, or until POST /keylat/stop or the client hangs up
  any other request (a title, a quota check, a plain prompt)        the reply "ok", streamed or whole as asked
POST /v1/messages/count_tokens  {"input_tokens": 1}
POST /keylat/stop               ends every running stream at its next chunk (its turn then ends as a model's does);
                                a later prompt streams again
GET  /keylat/state              {"streams_started", "streams_live", "chunks", "requests"}
Everything else answers {} so a client's side requests do not stall it. It binds 127.0.0.1 only, on a port the
kernel picks, written to --port-file once it listens.
"""
from __future__ import annotations

import argparse
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

MARK = "keylat-stream"
WORDS = ("the reply keeps streaming while the keys are typed so every frame has text to draw and lay out "
         "beside the caret and the measured glyph is the one the person asked for").split()

state = {"streams_started": 0, "streams_live": 0, "chunks": 0, "requests": 0}
lock = threading.Lock()
generation = [0]  # POST /keylat/stop raises it; a stream ends when it is no longer the one it started under
opts = argparse.Namespace(seconds=900.0, rate=20.0, log=None)


def note(line: str):
    if opts.log:
        with lock, open(opts.log, "a") as handle:
            handle.write(f"{time.time():.3f} {line}\n")


def last_user_text(body: dict) -> str:
    for message in reversed(body.get("messages") or []):
        if isinstance(message, dict) and message.get("role") == "user":
            content = message.get("content")
            if isinstance(content, str):
                return content
            return " ".join(str(block.get("text", "")) for block in content or [] if isinstance(block, dict))
    return ""


def chunk_text(n: int) -> str:
    """The `n`th chunk: three words, a line break after every 12th chunk, a blank line after every 60th."""
    words = " ".join(WORDS[(n * 3 + k) % len(WORDS)] for k in range(3))
    if n % 60 == 59:
        return words + ".\n\n"
    return words + ("\n" if n % 12 == 11 else " ")


class Route(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):  # the access log is `note`
        pass

    def body(self) -> dict:
        size = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(size) if size else b""
        try:
            value = json.loads(raw or b"{}")
        except ValueError:
            value = {}
        return value if isinstance(value, dict) else {}

    def answer(self, value: dict, status: int = 200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("request-id", "req_keylat")
        self.end_headers()
        self.wfile.write(data)

    def event(self, name: str, value: dict):
        self.wfile.write(f"event: {name}\ndata: {json.dumps(dict(value, type=name))}\n\n".encode())
        self.wfile.flush()

    def message(self, model: str) -> dict:
        return {"id": f"msg_keylat{state['requests']:06d}", "type": "message", "role": "assistant", "model": model,
                "content": [], "stop_reason": None, "stop_sequence": None,
                "usage": {"input_tokens": 10, "output_tokens": 1, "cache_creation_input_tokens": 0,
                          "cache_read_input_tokens": 0}}

    def do_GET(self):
        if self.path.startswith("/keylat/state"):
            with lock:
                return self.answer(dict(state))
        self.answer({})

    do_HEAD = do_GET

    def do_POST(self):
        body = self.body()
        path = self.path.split("?", 1)[0].rstrip("/")
        with lock:
            state["requests"] += 1
        if path == "/keylat/stop":
            with lock:
                generation[0] += 1
            return self.answer({"stopped": True})
        if path.endswith("/count_tokens"):
            return self.answer({"input_tokens": 1})
        if not path.endswith("/v1/messages"):
            return self.answer({})
        model = str(body.get("model") or "claude-keylat")
        long = bool(body.get("tools")) and MARK in last_user_text(body).lower()
        note(f"messages model={model} stream={bool(body.get('stream'))} tools={len(body.get('tools') or [])} long={long}")
        if not body.get("stream"):
            reply = self.message(model)
            reply.update(content=[{"type": "text", "text": "ok"}], stop_reason="end_turn")
            return self.answer(reply)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.send_header("request-id", "req_keylat")
        self.end_headers()
        self.close_connection = True
        sent = 0
        try:
            self.event("message_start", {"message": self.message(model)})
            self.event("content_block_start", {"index": 0, "content_block": {"type": "text", "text": ""}})
            if long:
                with lock:
                    state["streams_started"] += 1
                    state["streams_live"] += 1
                try:
                    started, mine = time.monotonic(), generation[0]
                    while generation[0] == mine and time.monotonic() - started < opts.seconds:
                        self.event("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": chunk_text(sent)}})
                        sent += 1
                        with lock:
                            state["chunks"] += 1
                        # Paced on the stream's own clock, so a slow write does not slow the reply's rate.
                        time.sleep(max(0.0, started + sent / opts.rate - time.monotonic()))
                finally:
                    with lock:
                        state["streams_live"] -= 1
            else:
                self.event("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": "ok"}})
                sent = 1
            self.event("content_block_stop", {"index": 0})
            self.event("message_delta", {"delta": {"stop_reason": "end_turn", "stop_sequence": None},
                                         "usage": {"output_tokens": max(1, sent * 4)}})
            self.event("message_stop", {})
        except (BrokenPipeError, ConnectionResetError):
            pass
        note(f"stream ended long={long} chunks={sent}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--seconds", type=float, default=900.0)
    parser.add_argument("--rate", type=float, default=20.0)
    parser.add_argument("--log")
    parser.parse_args(namespace=opts)
    if not 0 < opts.rate <= 1000 or not 0 < opts.seconds <= 7200:
        print("claude_code_key_latency_route: --rate 0..1000, --seconds 0..7200", file=sys.stderr)
        return 2
    server = ThreadingHTTPServer(("127.0.0.1", 0), Route)
    server.daemon_threads = True
    with open(opts.port_file, "w") as handle:
        handle.write(str(server.server_address[1]))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
