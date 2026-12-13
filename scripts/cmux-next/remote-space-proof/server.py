#!/usr/bin/env python3
"""Host side of remote-space-ssh-live.py's browser lane: proxy-demo/devserver.py plus three routes.

  python3 server.py --port N --root DIR --hop-log FILE

  /ws          WebSocket echo: each text frame comes back as "echo:<text> host=<hostname>".
  /ticks       server-sent events: COUNT (default 5) `data: tick-I host=<hostname>` events 100 ms apart,
               then `event: done`.
  /big?mb=N    N MiB (default 64, at most 512) of bytes(range(256)) repeated; `x-sha256` names its digest.
               `pace_ms=M` (at most 1000) waits M ms after each MiB, so a carrier cut lands in the body.
  /chat-link   a page that says "chat link host=<hostname>".

Every other path is devserver.py's (/, /hop, /healthz, /events). Every GET appends one line to the hop log
(path, peer, owner: the process that opened the connection, cmux-tui:<pid> through a cmux daemon).
devserver.py, linuxsockets.py and macsockets.py sit beside this file (the proof copies them).
"""
import argparse
import base64
import hashlib
import json
import socket
import struct
import sys
import time
from http import HTTPStatus
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import devserver  # noqa: E402

HOST = socket.gethostname()
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
BLOCK = bytes(range(256)) * 4096  # 1 MiB


def big_digest(mb: int) -> str:
    digest = hashlib.sha256()
    for _ in range(mb):
        digest.update(BLOCK)
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    parser.add_argument("--hop-log", type=Path, required=True)
    args = parser.parse_args()
    state = devserver.State(args.root.resolve(), None)
    state.hop_log = args.hop_log
    base = devserver.make_handler(state)

    class Handler(base):
        def log_hop(self) -> None:
            peer, peer_port = self.client_address[0], self.client_address[1]
            owner = devserver.peer_owner(peer, peer_port, self.server.server_address[1])
            with state.hop_log.open("a") as log:
                log.write(json.dumps({"t": time.time(), "path": self.path, "peer": peer, "owner": owner,
                                      "exe": devserver.owner_exe(owner)}) + "\n")

        def do_GET(self) -> None:  # noqa: N802
            path, _, query = self.path.partition("?")
            routes = {"/ws": self.websocket, "/ticks": self.ticks, "/big": self.big, "/chat-link": self.chat_link}
            if path not in routes:
                super().do_GET()
                return
            self.log_hop()
            routes[path](dict(part.split("=", 1) for part in query.split("&") if "=" in part))

        def chat_link(self, _query) -> None:
            body = f"<title>chat link</title><p>chat link host={HOST}</p>".encode()
            self._send(HTTPStatus.OK, body, "text/html; charset=utf-8")

        def big(self, query) -> None:
            mb = max(1, min(512, int(query.get("mb", "64"))))
            self.send_response(HTTPStatus.OK)
            self.send_header("content-type", "application/octet-stream")
            self.send_header("content-length", str(mb * len(BLOCK)))
            self.send_header("x-sha256", big_digest(mb))
            self.send_header("cache-control", "no-store")
            self.end_headers()
            pace = max(0, min(1000, int(query.get("pace_ms", "0")))) / 1000
            for _ in range(mb):
                self.wfile.write(BLOCK)
                if pace:
                    self.wfile.flush()
                    time.sleep(pace)  # sleep-ok: the body's own pacing, so a carrier cut lands in its middle

        def ticks(self, query) -> None:
            self.send_response(HTTPStatus.OK)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-store")
            self.end_headers()
            for index in range(1, int(query.get("count", "5")) + 1):
                self.wfile.write(f"data: tick-{index} host={HOST}\n\n".encode())
                self.wfile.flush()
                time.sleep(0.1)  # sleep-ok: the stream's own pacing, so the events arrive apart
            self.wfile.write(b"event: done\ndata: end\n\n")
            self.wfile.flush()
            self.close_connection = True

        def websocket(self, _query) -> None:
            key = self.headers.get("sec-websocket-key", "")
            if self.headers.get("upgrade", "").lower() != "websocket" or not key:
                self._send(HTTPStatus.BAD_REQUEST, b"websocket upgrade expected", "text/plain")
                return
            accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
            self.send_response(HTTPStatus.SWITCHING_PROTOCOLS)
            self.send_header("upgrade", "websocket")
            self.send_header("connection", "Upgrade")
            self.send_header("sec-websocket-accept", accept)
            self.end_headers()
            self.wfile.flush()
            self.close_connection = True
            while True:
                head = self.rfile.read(2)
                if len(head) < 2:
                    return
                opcode, length = head[0] & 0x0F, head[1] & 0x7F
                if length == 126:
                    length = struct.unpack(">H", self.rfile.read(2))[0]
                elif length == 127:
                    length = struct.unpack(">Q", self.rfile.read(8))[0]
                mask = self.rfile.read(4) if head[1] & 0x80 else b"\0\0\0\0"
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(length)))
                if opcode == 0x8:
                    self.wfile.write(b"\x88\x00")
                    self.wfile.flush()
                    return
                if opcode == 0x9:
                    self.frame(0xA, data)
                elif opcode == 0x1:
                    self.frame(0x1, f"echo:{data.decode(errors='replace')} host={HOST}".encode())

        def frame(self, opcode: int, payload: bytes) -> None:
            size = len(payload)
            head = bytes([0x80 | opcode]) + (bytes([size]) if size < 126 else bytes([126]) + struct.pack(">H", size))
            self.wfile.write(head + payload)
            self.wfile.flush()

    httpd = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    httpd.daemon_threads = True
    sys.stderr.write(f"serving on http://localhost:{args.port}/ host={HOST}\n")
    httpd.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
