#!/usr/bin/env python3
"""A stand-in Cloud machine for `cmux-tui link project serve` (projection-serve-heap.sh): it takes the head and the
whole folder's manifest (`projection.serve`, LineWriter lines), answers each with `ok` and `"wire": 2`, keeps the
dial open, and answers any other ask `ok`. It never reads a file: the bench measures what the Mac's server holds
for the listing, not reads. Usage: machine.py SOCKET LOG"""
import base64
import json
import os
import socket
import sys
import threading


def unescape(line: bytes) -> bytes:
    out, at = bytearray(), 0
    while at < len(line):
        if line[at] == 0x5C and at + 1 < len(line):
            out.append(10 if line[at + 1] == ord("n") else 0x5C)
            at += 2
        else:
            out.append(line[at])
            at += 1
    return bytes(out)


def handle(conn: socket.socket, log) -> None:
    reader = conn.makefile("rb")
    try:
        ask = json.loads(reader.readline())
    except ValueError:
        conn.close()
        return
    if ask.get("cmd") != "projection.serve":
        conn.sendall((json.dumps({"id": ask.get("id"), "ok": True, "data": {}}) + "\n").encode())
        conn.close()
        return
    want, got = int(ask.get("manifest_bytes") or 0), 0
    while got < want:
        line = reader.readline().rstrip(b"\n")
        if not line:
            break
        got += len(base64.b64decode(line[1:])) if line[:1] == b"~" else len(unescape(line[1:]))
    log.write(json.dumps({key: ask.get(key) for key in ("head", "extend", "redial", "manifest_bytes")}) + "\n")
    log.flush()
    conn.sendall((json.dumps({"id": 1, "ok": True, "data": {"wire": 2, "mount_ms": 1}}) + "\n").encode())
    while reader.read(65536):
        pass


def main() -> None:
    path, log_path = sys.argv[1], sys.argv[2]
    if os.path.exists(path):
        os.unlink(path)
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen(64)
    with open(log_path, "a", encoding="utf-8") as log:
        while True:
            conn, _ = server.accept()
            threading.Thread(target=handle, args=(conn, log), daemon=True).start()


if __name__ == "__main__":
    main()
