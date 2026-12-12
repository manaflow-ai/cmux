#!/usr/bin/env python3
"""A fake shared `codex app-server` for the Codex pool tests (tests/codex_pool.rs).

`app-server --listen unix://PATH` serves WebSocket connections on PATH as Codex 0.174 does: each
connection initializes on its own; `thread/start` makes a thread the connection subscribes to and
tells every connection it started (`thread/started`, `thread/status/changed`), as Codex does;
`thread/resume` subscribes again; `thread/unsubscribe` and a closed connection drop the
subscription, and a thread with none unloads (`thread/closed`). `turn/start` sends its item and
`turn/completed` to the thread's subscribers only; a turn whose input names `STALL-<n>` stops
after its prompt item (`STALLTOOL-<n>` after a command item) the first time any server runs it,
so a test can end the server mid-turn, and completes when run again. Every request is written to
FAKE_POOL_LOG (one JSON line each, with the connection's number and this process's pid);
`initialize` answers the pid, the keeper's (the parent's) and `env`: this process's own
`ACPMUX_*` and `CMUX_*` variables, so a test reads which chat's marks a server carries.

Without `--listen` it is a plain stdio app-server whose `initialize` answers `{"mode": "stdio"}`.
FAKE_POOL_NO_LISTEN=1 exits at once when asked to listen (a Codex too old for it), and its
`app-server --help` names no `unix://`. `--version` answers `codex-cli $FAKE_CODEX_VERSION`
(0.174.0 by default), as the pool's version gate asks.
"""
import asyncio
import base64
import hashlib
import json
import os
import struct
import sys

LOG = os.environ.get("FAKE_POOL_LOG")
ENV = {k: v for k, v in os.environ.items() if k.startswith(("ACPMUX_", "CMUX_"))}


def log(entry):
    if LOG:
        with open(LOG, "a") as f:
            f.write(json.dumps(entry) + "\n")


def stdio():
    for line in sys.stdin:
        msg = json.loads(line)
        if "id" not in msg:
            continue
        result = {"mode": "stdio", "pid": os.getpid(), "env": ENV} if msg.get("method") == "initialize" else {}
        if msg.get("method") == "thread/start":
            result = {"thread": {"id": f"stdio-thread-{os.getpid()}"}}
        log({"conn": "stdio", "pid": os.getpid(), "msg": msg})
        print(json.dumps({"id": msg["id"], "result": result}), flush=True)


class Conn:
    def __init__(self, n, reader, writer):
        self.n, self.reader, self.writer = n, reader, writer

    async def handshake(self):
        head = await self.reader.readuntil(b"\r\n\r\n")
        key = [l.split(b":", 1)[1].strip() for l in head.split(b"\r\n") if l.lower().startswith(b"sec-websocket-key")][0]
        accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()).decode()
        self.writer.write(f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n".encode())
        await self.writer.drain()

    async def recv(self):
        while True:
            h = await self.reader.readexactly(2)
            op, n = h[0] & 0x0F, h[1] & 0x7F
            if n == 126:
                n = struct.unpack(">H", await self.reader.readexactly(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", await self.reader.readexactly(8))[0]
            mask = await self.reader.readexactly(4) if h[1] & 0x80 else b"\0\0\0\0"
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(await self.reader.readexactly(n)))
            if op == 8:
                return None
            if op == 1:
                return json.loads(data)

    def send(self, msg):
        data = json.dumps(msg).encode()
        n = len(data)
        hdr = bytes([0x81]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack(">H", n) if n < 65536 else bytes([127]) + struct.pack(">Q", n))
        try:
            self.writer.write(hdr + data)
        except Exception:
            pass


class Server:
    def __init__(self):
        self.conns = {}
        self.subs = {}  # thread -> set of conn numbers
        self.loaded = set()
        self.count = 0
        self.threads = 0
        self.turns = 0

    def broadcast(self, msg):
        for c in list(self.conns.values()):
            c.send(msg)

    def drop(self, n, tid):
        self.subs.get(tid, set()).discard(n)
        if tid in self.loaded and not self.subs.get(tid):
            self.loaded.discard(tid)
            self.broadcast({"method": "thread/closed", "params": {"threadId": tid}})
            log({"pid": os.getpid(), "unloaded": tid})

    async def serve(self, reader, writer):
        self.count += 1
        c = Conn(self.count, reader, writer)
        await c.handshake()
        self.conns[c.n] = c
        try:
            while True:
                msg = await c.recv()
                if msg is None:
                    break
                log({"conn": c.n, "pid": os.getpid(), "msg": msg})
                if "id" not in msg:
                    continue
                method, params = msg.get("method"), msg.get("params") or {}
                result = {}
                if method == "initialize":
                    result = {"mode": "shared", "pid": os.getpid(), "keeper": os.getppid(), "conn": c.n, "env": ENV}
                elif method == "thread/start":
                    self.threads += 1
                    tid = f"pool-thread-{self.threads}"
                    self.subs.setdefault(tid, set()).add(c.n)
                    self.loaded.add(tid)
                    self.broadcast({"method": "thread/started", "params": {"thread": {"id": tid, "parentThreadId": None}}})
                    self.broadcast({"method": "thread/status/changed", "params": {"threadId": tid, "status": {"type": "idle"}}})
                    result = {"thread": {"id": tid}}
                elif method == "thread/resume":
                    tid = params["threadId"]
                    self.subs.setdefault(tid, set()).add(c.n)
                    self.loaded.add(tid)
                    result = {"thread": {"id": tid}}
                elif method == "thread/unsubscribe":
                    tid = params["threadId"]
                    self.drop(c.n, tid)
                    result = {"status": "unsubscribed"}
                elif method == "thread/loaded/list":
                    result = {"data": sorted(self.loaded), "nextCursor": None}
                elif method == "turn/start":
                    tid = params["threadId"]
                    self.turns += 1
                    turn = f"turn-{os.getpid()}-{self.turns}"
                    c.send({"id": msg["id"], "result": {"turn": {"id": turn}}})
                    text = json.dumps(params.get("input"))
                    stall = next((w.strip('"\\[]{}:,') for w in text.split() if w.strip('"').startswith("STALL")), None)
                    marker = f"{LOG}.{stall}" if stall and LOG else None
                    if marker and not os.path.exists(marker):
                        open(marker, "w").close()
                        for n in self.subs.get(tid, ()):
                            self.conns[n].send({"method": "item/started", "params": {"threadId": tid, "turnId": turn, "item": {"type": "userMessage", "id": "u"}}})
                            if stall.startswith("STALLTOOL"):
                                self.conns[n].send({"method": "item/started", "params": {"threadId": tid, "turnId": turn, "item": {"type": "commandExecution", "id": "c"}}})
                        log({"pid": os.getpid(), "stalled": stall, "turn": turn})
                        continue
                    for n in self.subs.get(tid, ()):
                        self.conns[n].send({"method": "item/completed", "params": {"threadId": tid, "item": {"type": "agentMessage", "text": "ok"}}})
                        self.conns[n].send({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn, "status": "completed"}}})
                    continue
                c.send({"id": msg["id"], "result": result})
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        finally:
            self.conns.pop(c.n, None)
            for tid in list(self.subs):
                if c.n in self.subs[tid]:
                    self.drop(c.n, tid)
            writer.close()


async def listen(path):
    server = Server()
    s = await asyncio.start_unix_server(server.serve, path)
    async with s:
        await s.serve_forever()


def main():
    args = sys.argv[1:]
    if args == ["--version"]:
        print(f"codex-cli {os.environ.get('FAKE_CODEX_VERSION', '0.174.0')}")
        return
    if "--help" in args:
        no_listen = os.environ.get("FAKE_POOL_NO_LISTEN") == "1"
        print("--listen <URL>  stdio://" + ("" if no_listen else ", unix://, unix://PATH"))
        return
    if "--listen" in args:
        if os.environ.get("FAKE_POOL_NO_LISTEN") == "1":
            sys.exit(2)
        url = args[args.index("--listen") + 1]
        asyncio.run(listen(url.removeprefix("unix://")))
    else:
        stdio()


if __name__ == "__main__":
    main()
