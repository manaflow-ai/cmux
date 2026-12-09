#!/usr/bin/env python3
"""A local TCP port that reaches HOST:PORT on the tailnet through a userspace tailscaled's SOCKS5.

stable-node-vm-move.sh runs every tailnet node as an unprivileged process (no docker, no tun device),
so the front's plain TCP dial to a backend goes to this forwarder on 127.0.0.1, which opens each
connection through the uplink tailscaled's SOCKS5 server to the backend's tailnet IP.
Usage: socks_forward.py LISTEN_PORT SOCKS_PORT HOST PORT   (prints "listening PORT" once bound)
"""
import socket
import sys
import threading

LISTEN, SOCKS, HOST, PORT = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], int(sys.argv[4])


def recvn(s, n):
    data = b""
    while len(data) < n:
        chunk = s.recv(n - len(data))
        if not chunk:
            raise OSError("socks closed")
        data += chunk
    return data


def dial():
    s = socket.create_connection(("127.0.0.1", SOCKS), timeout=15)
    s.sendall(b"\x05\x01\x00")
    if recvn(s, 2) != b"\x05\x00":
        raise OSError("socks auth refused")
    host = HOST.encode()
    s.sendall(b"\x05\x01\x00\x03" + bytes([len(host)]) + host + PORT.to_bytes(2, "big"))
    head = recvn(s, 4)
    if head[1] != 0:
        raise OSError(f"socks connect failed code {head[1]}")
    rest = {1: 4, 4: 16}.get(head[3])
    if rest is None:
        rest = recvn(s, 1)[0]
    recvn(s, rest + 2)
    s.settimeout(None)
    return s


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def serve(conn):
    try:
        upstream = dial()
    except OSError as e:
        print(f"dial {HOST}:{PORT}: {e}", file=sys.stderr, flush=True)
        conn.close()
        return
    back = threading.Thread(target=pipe, args=(upstream, conn), daemon=True)
    back.start()
    pipe(conn, upstream)
    back.join()
    conn.close()
    upstream.close()


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", LISTEN))
    srv.listen(128)
    print(f"listening {srv.getsockname()[1]}", flush=True)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=serve, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
