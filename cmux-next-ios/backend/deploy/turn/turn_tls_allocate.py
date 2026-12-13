#!/usr/bin/env python3
"""One TURN Allocate over TLS against a live relay (RFD 0088), stdlib only, no UDP at all.

    turn_tls_allocate.py HOST [--port 443] [--credentials-file F] [--ca FILE] [--relay-check] [--burst N]

Connects TLS to HOST:PORT (SNI and certificate checked against HOST unless --insecure), sends an RFC 5766
Allocate (REQUESTED-TRANSPORT UDP), answers the 401 with long-term credentials (key MD5(user:realm:pass),
MESSAGE-INTEGRITY), and prints the relayed address the server gave. With --relay-check a second TLS allocation
is opened, each permits the other's relayed address, and 1200 random bytes go A -> relay -> B and back: the
relay carried data with no UDP leg on the client side. Then both deallocate (Refresh, lifetime 0).
Credentials are either the pair `/v1/ice` hands out (TURN_USER, TURN_CREDENTIAL), or minted from the shared secret
(ETURNAL_SECRET or --credentials-file) exactly as the Worker mints them: username "<expiry>:cmux", password base64
HMAC-SHA1 of it under the secret, living --ttl seconds. None of them is ever printed or taken from argv. Exit 0 only on an allocation.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import os
import socket
import ssl
import struct
import sys
import time

MAGIC = 0x2112A442
ALLOCATE, REFRESH = 0x0003, 0x0004
A_USERNAME, A_MI, A_ERROR, A_REALM, A_NONCE = 0x0006, 0x0008, 0x0009, 0x0014, 0x0015
A_LIFETIME, A_XOR_RELAYED, A_REQ_TRANSPORT, A_XOR_MAPPED, A_SOFTWARE = 0x000D, 0x0016, 0x0019, 0x0020, 0x8022
A_XOR_PEER, A_DATA = 0x0012, 0x0013
CREATE_PERMISSION, SEND_INDICATION, DATA_INDICATION = 0x0008, 0x0016, 0x0017


def attr(kind: int, value: bytes) -> bytes:
    return struct.pack("!HH", kind, len(value)) + value + b"\0" * (-len(value) % 4)


def message(method: int, attrs: list[tuple[int, bytes]], key: bytes | None = None) -> bytes:
    tid = os.urandom(12)
    body = b"".join(attr(k, v) for k, v in attrs)
    if key is not None:  # MESSAGE-INTEGRITY covers the header with the length counting the MI attribute itself
        head = struct.pack("!HHI", method, len(body) + 24, MAGIC) + tid
        body += attr(A_MI, hmac.new(key, head + body, hashlib.sha1).digest())
    return struct.pack("!HHI", method, len(body), MAGIC) + tid + body


def read_message(sock: ssl.SSLSocket) -> tuple[int, dict[int, bytes]]:
    def exactly(n: int) -> bytes:
        buf = b""
        while len(buf) < n:
            chunk = sock.recv(n - len(buf))
            if not chunk:
                raise ConnectionError("the relay closed the TLS connection")
            buf += chunk
        return buf
    kind, length, magic = struct.unpack("!HHI", exactly(8))
    exactly(12)
    if magic != MAGIC:
        raise ValueError(f"not a STUN reply (magic {magic:#x})")
    body, attrs, i = exactly(length), {}, 0
    while i + 4 <= len(body):
        k, n = struct.unpack("!HH", body[i:i + 4])
        attrs.setdefault(k, body[i + 4:i + 4 + n])
        i += 4 + n + (-n % 4)
    return kind, attrs


def xor_address(value: bytes) -> str:
    family, port = value[1], struct.unpack("!H", value[2:4])[0] ^ (MAGIC >> 16)
    if family == 1:
        return f"{socket.inet_ntoa(struct.pack('!I', struct.unpack('!I', value[4:8])[0] ^ MAGIC))}:{port}"
    return f"[ipv6 family {family}]:{port}"


def xor_encode(address: str) -> bytes:
    host, port = address.rsplit(":", 1)
    ip = struct.unpack("!I", socket.inet_aton(host))[0] ^ MAGIC
    return struct.pack("!BBHI", 0, 1, int(port) ^ (MAGIC >> 16), ip)


def error(attrs: dict[int, bytes]) -> str:
    e = attrs.get(A_ERROR, b"\0\0\0\0")
    return f"{e[2] * 100 + e[3]} {e[4:].decode(errors='replace')}"


class Session:
    """One TLS connection to the relay with one allocation on it."""

    def __init__(self, a: argparse.Namespace, ctx: ssl.SSLContext, user: str, cred: str):
        self.a, self.user, self.cred = a, user, cred
        raw = socket.create_connection((a.host, a.port), timeout=10)
        self.s = ctx.wrap_socket(raw, server_hostname=a.host)
        self.key, self.auth, self.relayed = b"", [], ""

    def tls_line(self) -> str:
        cert = self.s.getpeercert() or {}
        names = ",".join(v for k, v in cert.get("subjectAltName", ()) if k == "DNS") or "unchecked"
        return (f"tls: {self.s.version()} to {self.a.host}:{self.a.port} ({self.s.getpeername()[0]}), "
                f"certificate for {names}")

    def allocate(self) -> tuple[int, dict[int, bytes]]:
        transport = bytes([17, 0, 0, 0])
        self.s.sendall(message(ALLOCATE, [(A_REQ_TRANSPORT, transport)]))
        kind, attrs = read_message(self.s)
        if kind != 0x0113 or A_NONCE not in attrs:
            raise RuntimeError(f"the first Allocate got {kind:#06x} {error(attrs)}, not a 401 challenge")
        realm = attrs.get(A_REALM, b"")
        self.realm = realm.decode()
        self.key = hashlib.md5(f"{self.user}:{self.realm}:{self.cred}".encode()).digest()
        self.auth = [(A_USERNAME, self.user.encode()), (A_REALM, realm), (A_NONCE, attrs[A_NONCE])]
        self.s.sendall(message(ALLOCATE, [(A_REQ_TRANSPORT, transport), *self.auth], self.key))
        kind, attrs = read_message(self.s)
        if kind != 0x0103 or A_XOR_RELAYED not in attrs:
            raise RuntimeError(f"Allocate got {kind:#06x} {error(attrs)}")
        self.relayed = xor_address(attrs[A_XOR_RELAYED])
        return kind, attrs

    def permit(self, peer: str) -> None:
        self.s.sendall(message(CREATE_PERMISSION, [(A_XOR_PEER, xor_encode(peer)), *self.auth], self.key))
        kind, attrs = read_message(self.s)
        if kind != 0x0108:
            raise RuntimeError(f"CreatePermission for {peer} got {kind:#06x} {error(attrs)}")

    def send(self, peer: str, data: bytes) -> None:
        self.s.sendall(message(SEND_INDICATION, [(A_XOR_PEER, xor_encode(peer)), (A_DATA, data)]))

    def receive(self) -> tuple[str, bytes]:
        while True:
            kind, attrs = read_message(self.s)
            if kind == DATA_INDICATION:
                return xor_address(attrs.get(A_XOR_PEER, b"\0" * 8)), attrs.get(A_DATA, b"")

    def close(self) -> str:
        if not self.relayed:
            self.s.close()
            return "no allocation to release"
        try:
            self.s.sendall(message(REFRESH, [(A_LIFETIME, struct.pack("!I", 0)), *self.auth], self.key))
            kind, attrs = read_message(self.s)
            return "deallocated" if kind == 0x0104 else f"deallocate got {kind:#06x} {error(attrs)}; it expires"
        finally:
            self.s.close()


def burst(a: argparse.Namespace, ctx: ssl.SSLContext, user: str, cred: str) -> tuple[list[float], list[str]]:
    """A.burst allocations started together (TLS connect through Allocate success): their times in ms, and the
    failures' reasons. All are held until every one finished, then released."""
    import threading
    gate, lock, ok, failed, held = threading.Barrier(a.burst), threading.Lock(), [], [], []

    def one() -> None:
        try:
            gate.wait(30)
            started = time.monotonic()
            sess = Session(a, ctx, user, cred)
            with lock:
                held.append(sess)
            sess.allocate()
            with lock:
                ok.append((time.monotonic() - started) * 1000)
        except Exception as e:  # noqa: BLE001 - every failure is counted with its kind
            with lock:
                failed.append(f"{type(e).__name__}: {str(e)[:80]}")

    threads = [threading.Thread(target=one) for _ in range(a.burst)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(60)
    for sess in held:
        try:
            sess.close()
        except (OSError, ValueError, ConnectionError):
            pass
    return ok, failed


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("host")
    p.add_argument("--port", type=int, default=443)
    # Credentials never go on a command line (a CI job echoes its command into a public log; cmux#71255 leaked a
    # 1-hour one that way) and are never printed: they come from the environment or a root-only file.
    p.add_argument("--credentials-file", help="a file whose first line is the relay's shared secret "
                   "(read, never echoed); else $ETURNAL_SECRET, or TURN_USER and TURN_CREDENTIAL from /v1/ice")
    p.add_argument("--ttl", type=int, default=600, help="seconds a minted credential lives (default 600)")
    p.add_argument("--challenge-only", action="store_true",
                   help="no credentials: TLS, one unauthenticated Allocate, and the relay's 401 challenge (proves an "
                   "off-box client reaches eturnal over TLS and leaves its address in eturnal's log)")
    p.add_argument("--burst", type=int, default=0, metavar="N",
                   help="also run N TLS allocations at once and report how many succeed and the p95 time")
    p.add_argument("--ca", help="a PEM CA file instead of the system roots")
    p.add_argument("--insecure", action="store_true", help="skip certificate checks (a loopback test only)")
    p.add_argument("--relay-check", action="store_true",
                   help="also open a second TLS allocation and send bytes between the two relayed addresses")
    a = p.parse_args(argv)
    user, cred = os.environ.get("TURN_USER"), os.environ.get("TURN_CREDENTIAL")
    secret = os.environ.get("ETURNAL_SECRET")
    if a.credentials_file:
        with open(a.credentials_file, encoding="utf-8") as f:
            secret = f.readline().strip()
    if secret:
        user = f"{int(time.time()) + a.ttl}:cmux"
        cred = base64.b64encode(hmac.new(secret.encode(), user.encode(), hashlib.sha1).digest()).decode()
    if not (user and cred) and not a.challenge_only:
        p.error("set ETURNAL_SECRET or --credentials-file (the shared secret), or TURN_USER and TURN_CREDENTIAL")
    ctx = ssl.create_default_context(cafile=a.ca)
    if a.insecure:
        ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
    if a.challenge_only:
        started = time.monotonic()
        with socket.create_connection((a.host, a.port), timeout=10) as raw, \
                ctx.wrap_socket(raw, server_hostname=a.host) as s:
            sess = Session.__new__(Session)
            sess.a, sess.s = a, s
            print(sess.tls_line())
            s.sendall(message(ALLOCATE, [(A_REQ_TRANSPORT, bytes([17, 0, 0, 0]))]))
            kind, attrs = read_message(s)
            ms = (time.monotonic() - started) * 1000
            if kind != 0x0113 or A_NONCE not in attrs:
                print(f"FAIL: unauthenticated Allocate got {kind:#06x} {error(attrs)}, not a 401 challenge",
                      file=sys.stderr)
                return 1
            print(f"PASS: TURN over TLS answered in {ms:.0f} ms: {error(attrs)} challenge, realm "
                  f"{attrs.get(A_REALM, b'').decode()}, server {attrs.get(A_SOFTWARE, b'?').decode(errors='replace')} "
                  "(no credentials used)")
            s.sendall(message(0x0001, []))  # a STUN Binding: no credentials; the reply says who eturnal sees
            kind, attrs = read_message(s)
            if kind != 0x0101 or A_XOR_MAPPED not in attrs:
                print(f"FAIL: Binding got {kind:#06x} {error(attrs)}", file=sys.stderr)
                return 1
            seen = xor_address(attrs[A_XOR_MAPPED])
            print(f"eturnal sees this client as {seen}" + (" (loopback: the proxy hides the client address; "
                  "PROXY protocol is off)" if seen.startswith("127.") else ""))
            if seen.startswith("127.") and a.host not in ("localhost", "127.0.0.1"):
                return 1
        return 0
    sessions: list[Session] = []
    try:
        started = time.monotonic()
        one = Session(a, ctx, user, cred)
        sessions.append(one)
        print(one.tls_line())
        _, attrs = one.allocate()
        ms = (time.monotonic() - started) * 1000
        lifetime = struct.unpack("!I", attrs[A_LIFETIME])[0] if A_LIFETIME in attrs else 0
        mapped = xor_address(attrs[A_XOR_MAPPED]) if A_XOR_MAPPED in attrs else "?"
        software = attrs.get(A_SOFTWARE, b"?").decode(errors="replace")
        print(f"PASS: allocated over TLS in {ms:.0f} ms: relayed {one.relayed}, mapped {mapped}, "
              f"lifetime {lifetime} s, server {software}, realm {one.realm}")
        if a.relay_check:
            two = Session(a, ctx, user, cred)
            sessions.append(two)
            two.allocate()
            one.permit(two.relayed)
            two.permit(one.relayed)
            payload = os.urandom(1200)
            started = time.monotonic()
            one.send(two.relayed, payload)
            peer, got = two.receive()
            two.send(one.relayed, got)
            back_peer, back = one.receive()
            ms = (time.monotonic() - started) * 1000
            if got != payload or back != payload or peer != one.relayed or back_peer != two.relayed:
                print(f"FAIL: relayed bytes came back wrong (from {peer}, {back_peer})", file=sys.stderr)
                return 1
            print(f"PASS: {len(payload)} bytes relayed {one.relayed} -> {two.relayed} and back over TLS "
                  f"only, round trip {ms:.0f} ms")
        if a.burst:
            ok, failed = burst(a, ctx, user, cred)
            ok.sort()
            p95 = ok[max(0, -(-len(ok) * 95 // 100) - 1)] if ok else 0
            reasons = sorted({r for r in failed})
            print(f"{'PASS' if not failed else 'FAIL'}: burst {len(ok)}/{a.burst} TLS allocations succeeded at once, "
                  f"p50 {ok[len(ok) // 2] if ok else 0:.0f} ms, p95 {p95:.0f} ms, max {ok[-1] if ok else 0:.0f} ms"
                  + (f"; failures: {', '.join(reasons)[:300]}" if failed else ""))
            if failed:
                return 1
    except (RuntimeError, OSError, ValueError, ConnectionError) as e:
        print(f"FAIL: {e}", file=sys.stderr)
        return 1
    finally:
        for sess in sessions:
            try:
                print(sess.close())
            except (OSError, ValueError, ConnectionError):
                pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
