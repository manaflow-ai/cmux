#!/usr/bin/env python3
"""Dev-server fixture for remote-host-matrix.py. Standard library only; runs on macOS, Linux, Windows.

It binds 127.0.0.1 on a free port and prints where it listens, as a dev server does, so the daemon's
`terminal-ports` finds it from the terminal text. Routes:

  GET  /healthz        JSON {pid, started}: the same pid after a link drop proves the server survived
  GET  /bytes?n=N      N deterministic bytes; header X-Sha256 is their digest
  POST /echo           the request body back
  POST /sink           JSON {len, sha256} of the request body
  GET  /ws             WebSocket echo (text and binary frames)
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import socket
import struct
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

STARTED = time.time()
BLOCK = hashlib.sha256(b"cmux-remote-host-matrix").digest() * 2048  # 64 KiB


def payload(n: int):
    """Yield n deterministic bytes in 64 KiB blocks."""
    while n > 0:
        chunk = BLOCK[: min(n, len(BLOCK))]
        n -= len(chunk)
        yield chunk


def digest(n: int) -> str:
    h = hashlib.sha256()
    for chunk in payload(n):
        h.update(chunk)
    return h.hexdigest()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep the terminal quiet: its text is what terminal-ports reads
        pass

    def _send(self, code: int, body: bytes, ctype: str = "application/json", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _body(self) -> bytes:
        n = int(self.headers.get("Content-Length") or 0)
        out = bytearray()
        while len(out) < n:
            chunk = self.rfile.read(min(1 << 16, n - len(out)))
            if not chunk:
                break
            out += chunk
        return bytes(out)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/healthz":
            self._send(200, json.dumps({"pid": os.getpid(), "started": STARTED}).encode())
        elif url.path == "/bytes":
            n = int(parse_qs(url.query).get("n", ["0"])[0])
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(n))
            self.send_header("X-Sha256", digest(n))
            self.end_headers()
            for chunk in payload(n):
                self.wfile.write(chunk)
        elif url.path == "/ws" and self.headers.get("Upgrade", "").lower() == "websocket":
            self._websocket()
        else:
            self._send(404, b"{}")

    def do_POST(self):
        body = self._body()
        if self.path == "/echo":
            self._send(200, body, "application/octet-stream")
        elif self.path == "/sink":
            self._send(200, json.dumps({"len": len(body), "sha256": hashlib.sha256(body).hexdigest()}).encode())
        else:
            self._send(404, b"{}")

    def _websocket(self):
        key = self.headers["Sec-WebSocket-Key"].encode()
        accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()
        self.wfile.flush()
        while True:
            head = self.rfile.read(2)
            if len(head) < 2:
                return
            opcode, n = head[0] & 0x0F, head[1] & 0x7F
            if n == 126:
                n = struct.unpack(">H", self.rfile.read(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self.rfile.read(8))[0]
            mask = self.rfile.read(4) if head[1] & 0x80 else b"\0\0\0\0"
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(n)))
            if opcode == 8:
                self.wfile.write(b"\x88\x00")
                return
            hdr = bytes([0x80 | opcode])
            hdr += bytes([len(data)]) if len(data) < 126 else (b"\x7e" + struct.pack(">H", len(data)))
            self.wfile.write(hdr + data)
            self.wfile.flush()


def main() -> int:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    port = server.server_address[1]
    print(f"rsm-devserver pid {os.getpid()} ready", flush=True)
    print(f"  Local:   http://127.0.0.1:{port}/", flush=True)
    sys.stdout.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    socket.setdefaulttimeout(None)
    raise SystemExit(main())
