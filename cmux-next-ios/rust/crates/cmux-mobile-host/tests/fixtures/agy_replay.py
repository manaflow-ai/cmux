#!/usr/bin/env python3
"""Plays a captured Antigravity (agy 1.5.24) inline session in a terminal, the way agy behaves.

agy-inline-stream.bin.gz holds the PTY output of one plan-mode prompt (`agy --mode plan -i ...`),
recorded at 120x40: chunks of (milliseconds u32 LE, length u32 LE, bytes). This program writes
them at their recorded times divided by SCALE, from START seconds on, LOOPS times. On SIGWINCH it
does what agy does on every resize: clears the screen and the scrollback
(`ESC[H ESC[2J ESC[3J`) and prints the conversation again, here the newest 40 KB of the text
printed so far (agy's reprints measured 3 to 40 KB).

Usage: agy_replay.py FIXTURE [SCALE] [START] [LOOPS]
"""

import gzip
import re
import signal
import struct
import sys
import time

fixture = sys.argv[1]
scale = float(sys.argv[2]) if len(sys.argv) > 2 else 1.0
start = float(sys.argv[3]) if len(sys.argv) > 3 else 0.0
loops = int(sys.argv[4]) if len(sys.argv) > 4 else 1

raw = gzip.open(fixture, "rb").read()
chunks = []
at = 0
while at + 8 <= len(raw):
    ms, length = struct.unpack_from("<II", raw, at)
    chunks.append((ms / 1000.0, raw[at + 8 : at + 8 + length]))
    at += 8 + length
chunks = [(t - start, data) for t, data in chunks if t >= start]

out = sys.stdout.buffer
printed = bytearray()
resized = False
ESCAPES = re.compile(rb"\x1b\[[0-9;?<>=$ ]*[A-Za-z~]|\x1b\][^\x07]*\x07|\x1b[()][0-9A-Za-z]|\x1b[=>78]")


def on_winch(_signum, _frame):
    global resized
    resized = True


signal.signal(signal.SIGWINCH, on_winch)


def reprint():
    text = ESCAPES.sub(b"", bytes(printed))
    text = text.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    lines = [line for line in text.split(b"\n") if line.strip()]
    body = b"\r\n".join(lines)[-40 * 1024 :]
    out.write(b"\x1b[H\x1b[2J\x1b[3J" + body + b"\r\n")
    out.flush()


began = time.monotonic()
offset = 0.0
span = chunks[-1][0] if chunks else 0.0
for _ in range(loops):
    for t, data in chunks:
        due = began + (offset + t) / scale
        while True:
            if resized:
                resized = False
                reprint()
            left = due - time.monotonic()
            if left <= 0:
                break
            time.sleep(min(left, 0.02))
        out.write(data)
        out.flush()
        printed.extend(data)
        del printed[: max(0, len(printed) - 512 * 1024)]
    offset += span + 1.0
while True:
    if resized:
        resized = False
        reprint()
    time.sleep(0.05)
