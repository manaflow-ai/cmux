#!/usr/bin/env python3
"""Print the public key of a base64 Sparkle private key read on stdin.

The same answer as scripts/derive_sparkle_public_key.swift, with no compile: the signer runs
this, so it needs no Xcode or SDK (RFD 0217, Leo 2026-12-11: "signer only signs, compile anywhere").
A 32-byte key is an Ed25519 seed (RFC 8032 5.1.5 derives its public key); the old 96-byte key
carries its public key in its last 32 bytes. Standard library only (the signer has no pip).

  python3 scripts/ci/sparkle_public_key.py --stdin < key
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import sys

P = 2**255 - 19
D = (-121665 * pow(121666, -1, P)) % P
BY = (4 * pow(5, -1, P)) % P


def _x(y: int) -> int:
    xx = (y * y - 1) * pow(D * y * y + 1, -1, P) % P
    x = pow(xx, (P + 3) // 8, P)
    if (x * x - xx) % P:
        x = x * pow(2, (P - 1) // 4, P) % P
    return P - x if x & 1 else x


B = (_x(BY), BY, 1, _x(BY) * BY % P)


def _add(a: tuple, b: tuple) -> tuple:
    x1, y1, z1, t1 = a
    x2, y2, z2, t2 = b
    aa = (y1 - x1) * (y2 - x2) % P
    bb = (y1 + x1) * (y2 + x2) % P
    cc = 2 * t1 * t2 * D % P
    dd = 2 * z1 * z2 % P
    e, f, g, h = bb - aa, dd - cc, dd + cc, bb + aa
    return (e * f % P, g * h % P, f * g % P, e * h % P)


def public_key(seed: bytes) -> bytes:
    if len(seed) != 32:
        raise ValueError(f"an Ed25519 seed is 32 bytes, got {len(seed)}")
    h = hashlib.sha512(seed).digest()
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    q, r = (0, 1, 1, 0), B
    while a:
        if a & 1:
            q = _add(q, r)
        r = _add(r, r)
        a >>= 1
    zi = pow(q[2], -1, P)
    x, y = q[0] * zi % P, q[1] * zi % P
    return (y | (x & 1) << 255).to_bytes(32, "little")


def derive(text: str) -> str:
    b64 = text.strip()
    b64 += "=" * (-len(b64) % 4)
    try:
        data = base64.b64decode(b64, validate=True)
    except binascii.Error:
        raise ValueError("invalid base64 input") from None
    if len(data) == 32:
        return base64.b64encode(public_key(data)).decode()
    if len(data) == 96:
        return base64.b64encode(data[64:]).decode()
    raise ValueError(f"unexpected key length {len(data)} (expected 32 or 96)")


def main(argv: list[str]) -> int:
    if argv != ["--stdin"]:
        print("Usage: sparkle_public_key.py --stdin", file=sys.stderr)
        return 1
    text = sys.stdin.read()
    if not text.strip():
        print("Error: missing base64 private key on standard input", file=sys.stderr)
        return 1
    try:
        print(derive(text))
    except ValueError as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
