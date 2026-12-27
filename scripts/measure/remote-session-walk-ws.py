#!/usr/bin/env python3
"""remote-session-walk-ws.py URL_FILE: stdin and stdout over one binary WebSocket, for an ssh ProxyCommand on a Mac that reaches
the test machine only over https. URL_FILE holds one wss:// address. Standard library only."""
import base64, os, select, socket, ssl, struct, sys
from urllib.parse import urlsplit


def frame(data, op=2):
    n, key = len(data), os.urandom(4)
    head = bytes([0x80 | op]) + (bytes([0x80 | n]) if n < 126 else b"\xfe" + struct.pack(">H", n) if n < 65536
                                 else b"\xff" + struct.pack(">Q", n))
    pad = (key * (n // 4 + 1))[:n]
    return head + key + (int.from_bytes(data, "big") ^ int.from_bytes(pad, "big")).to_bytes(n, "big")


def main():
    url = urlsplit(open(sys.argv[1]).read().strip())
    raw = socket.create_connection((url.hostname, url.port or 443), timeout=20)
    raw.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s = ssl.create_default_context().wrap_socket(raw, server_hostname=url.hostname) if url.scheme == "wss" else raw
    s.sendall((f"GET {url.path or '/'} HTTP/1.1\r\nHost: {url.netloc}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {base64.b64encode(os.urandom(16)).decode()}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        more = s.recv(4096)
        if not more:
            sys.exit("the test machine closed the connection")
        buf += more
    head, buf = buf.split(b"\r\n\r\n", 1)
    if b" 101 " not in head.split(b"\r\n")[0] + b" ":
        sys.exit("no WebSocket: " + head.split(b"\r\n")[0].decode(errors="replace"))
    s.settimeout(None)
    while True:
        while len(buf) >= 2:
            n, at = buf[1] & 127, 2
            if n >= 126:
                size = 2 if n == 126 else 8
                if len(buf) < 2 + size:
                    break
                n, at = int.from_bytes(buf[2:2 + size], "big"), 2 + size
            if len(buf) < at + n:
                break
            op, data, buf = buf[0] & 15, buf[at:at + n], buf[at + n:]
            if op == 8:
                return
            if op == 9:
                s.sendall(frame(data, 10))
            elif op in (0, 2):
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
        ready = [s] if getattr(s, "pending", lambda: 0)() else select.select([s, 0], [], [])[0]
        if 0 in ready:
            data = os.read(0, 65536)
            if not data:
                return
            s.sendall(frame(data))
        if s in ready:
            more = s.recv(65536)
            if not more:
                return
            buf += more


if __name__ == "__main__":
    main()
