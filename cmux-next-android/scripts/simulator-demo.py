#!/usr/bin/env python3
"""Regenerate the debug simulator clip with Python 3 and ffmpeg (libx264).

This is the local motion fixture from BrowserEventsDemoTransport.swift.
A decoder consumes one big-endian, length-prefixed Annex-B picture per tick.
"""
import colorsys
import math
from pathlib import Path
import re
import struct
import subprocess
import tempfile

WIDTH, HEIGHT = 390, 760
WHITE = b"\xff" * 3


def picture(frame):
    x = frame * 9 % (WIDTH + 120) - 60

    def stripe(brightness):
        rgb = colorsys.hsv_to_rgb((frame % 180) / 180, .6, brightness)
        row = bytearray(bytes(round(v * 255) for v in rgb) * WIDTH)
        left, right = max(x, 0), min(WIDTH, x + 60)
        if right > left:
            row[left * 3:right * 3] = WHITE * (right - left)
        return row * 40

    dark, light = stripe(.45), stripe(.55)
    pixels = (dark + light) * 9 + dark
    for y in range(340, 420):
        dx = math.sqrt(40 ** 2 - (y - 379.5) ** 2)
        left = max(0, round(WIDTH - x - dx))
        right = min(WIDTH, round(WIDTH - x + dx))
        if right > left:
            pixels[(y * WIDTH + left) * 3:(y * WIDTH + right) * 3] = WHITE * (right - left)
    return pixels


def encode():
    with tempfile.TemporaryDirectory() as staging:
        path = Path(staging) / "clip.h264"
        command = [
            "ffmpeg", "-loglevel", "error", "-nostdin", "-y", "-f", "rawvideo",
            "-pix_fmt", "rgb24", "-s", f"{WIDTH}x{HEIGHT}", "-r", "30", "-i", "pipe:0",
            "-an", "-map_metadata", "-1", "-c:v", "libx264", "-profile:v", "baseline",
            "-pix_fmt", "yuv420p", "-preset", "medium", "-tune", "zerolatency",
            "-threads", "2", "-crf", "26", "-x264-params",
            "force-cfr=1:aud=1:repeat-headers=1:keyint=60:min-keyint=60:scenecut=0:"
            "bframes=0:threads=2:sliced-threads=0", "-f", "h264", str(path),
        ]
        with subprocess.Popen(command, stdin=subprocess.PIPE) as encoder:
            for frame in range(180):
                encoder.stdin.write(picture(frame))
            encoder.stdin.close()
            if encoder.wait():
                raise RuntimeError("AVC encoding failed")
        data = path.read_bytes()
    offsets = [match.start() for match in re.finditer(b"\0\0\0\1\x09", data)] + [len(data)]
    if len(offsets) != 181 or offsets[0] != 0:
        raise RuntimeError("Expected 180 access unit delimiters")
    return b"".join(struct.pack(">I", end - start) + data[start:end]
                    for start, end in zip(offsets, offsets[1:]))


if __name__ == "__main__":
    asset = Path(__file__).resolve().parents[1] / "app/src/debug/assets/simulator-demo.avc"
    asset.parent.mkdir(exist_ok=True, parents=True)
    asset.write_bytes(encode())
