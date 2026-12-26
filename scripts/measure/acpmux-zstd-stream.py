#!/usr/bin/env python3
"""Link bytes and time of a chat history on the phone's acpmux channel: today's per-message
deflate envelopes (cmux-mobile-host link_deflate.rs) against one zstd stream per channel,
flushed per message (zstd-stream-v2, cmux-mobile-link stream_zstd.rs), at the stream's settings.

Usage: python3.14 scripts/measure/acpmux-zstd-stream.py HISTORY.jsonl

HISTORY.jsonl holds one acpmux event record per line (a chat's history, as `_acpmux/events`
pages it). The script sends it as pages of 256 KiB, 1 MiB and 4 MiB (the sizes a phone reads),
as a small chat's first page, and as live updates (one record per message), and prints bytes on
the link and encode and decode seconds for each. Needs Python 3.14 (`compression.zstd`).
"""

import sys
import time
import zlib

from compression.zstd import CompressionParameter as P
from compression.zstd import DecompressionParameter as D
from compression.zstd import ZstdCompressor, ZstdDecompressor

# stream_zstd.rs: LEVEL, WINDOW_LOG, long-distance matching on.
STREAM = dict(level=3, wlog=24, ldm=True)
ENVELOPE_HEADER = 9


def pages(records, page_bytes):
    out, cur, size, rid = [], [], 0, 1
    for record in records:
        cur.append(record)
        size += len(record) + 1
        if size >= page_bytes:
            out.append(b'{"jsonrpc":"2.0","id":%d,"result":{"events":[' % rid + b",".join(cur) + b"]}}")
            rid, cur, size = rid + 1, [], 0
    if cur:
        out.append(b'{"jsonrpc":"2.0","id":%d,"result":{"events":[' % rid + b",".join(cur) + b"]}}")
    return out


def live(records):
    return [b'{"jsonrpc":"2.0","method":"_acpmux/event","params":{"event":' + r + b"}}" for r in records]


def deflate_envelopes(messages):
    """link_deflate::frame: messages of 1 KiB or more, fastest level, when smaller."""
    start, wire, bodies = time.perf_counter(), 0, []
    for message in messages:
        if len(message) < 1024:
            wire += len(message)
            continue
        c = zlib.compressobj(1, zlib.DEFLATED, -15)
        body = c.compress(message) + c.flush()
        if ENVELOPE_HEADER + len(body) >= len(message):
            wire += len(message)
            continue
        wire += ENVELOPE_HEADER + len(body)
        bodies.append(body)
    encode = time.perf_counter() - start
    start = time.perf_counter()
    for body in bodies:
        zlib.decompress(body, -15)
    return wire, encode, time.perf_counter() - start


def zstd_stream(messages, level, wlog, ldm):
    options = {P.compression_level: level, P.window_log: wlog, P.enable_long_distance_matching: int(ldm),
               P.checksum_flag: 0, P.content_size_flag: 0}
    encoder = ZstdCompressor(options=options)
    start = time.perf_counter()
    bodies = [encoder.compress(m, mode=ZstdCompressor.FLUSH_BLOCK) for m in messages]
    encode = time.perf_counter() - start
    decoder = ZstdDecompressor(options={D.window_log_max: wlog})
    start = time.perf_counter()
    for body, message in zip(bodies, messages):
        if decoder.decompress(body) != message:
            raise SystemExit("zstd stream did not read back")
    decode = time.perf_counter() - start
    return sum(ENVELOPE_HEADER + len(b) for b in bodies), encode, decode


def best_of(runs, measure):
    results = [measure() for _ in range(runs)]
    return results[0][0], min(r[1] for r in results), min(r[2] for r in results)


def main():
    records = [line for line in open(sys.argv[1], "rb").read().split(b"\n") if line]
    cases = [(f"pages of {kib} KiB", pages(records, kib << 10)) for kib in (256, 1024, 4096)]
    cases.append(("live updates, one record per message", live(records)))
    small = records[:400]
    cases.append(("small chat (400 records) as one page", pages(small, 1 << 40)))
    cases.append(("small chat as live updates", live(small)))
    print("| case | raw MB | deflate MB | enc ms | dec ms | zstd-stream MB | enc ms | dec ms |")
    print("|---|---|---|---|---|---|---|---|")
    for name, messages in cases:
        raw = sum(len(m) for m in messages)
        dw, de, dd = best_of(3, lambda: deflate_envelopes(messages))
        zw, ze, zd = best_of(3, lambda: zstd_stream(messages, **STREAM))
        print(f"| {name} | {raw / 1e6:.2f} | {dw / 1e6:.3f} | {de * 1e3:.0f} | {dd * 1e3:.0f} | "
              f"{zw / 1e6:.3f} | {ze * 1e3:.0f} | {zd * 1e3:.0f} |")


if __name__ == "__main__":
    main()
