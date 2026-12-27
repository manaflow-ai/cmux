#!/usr/bin/env python3
"""Generate the Android demo video matching MockArtifactSource.recordingURL().

The Swift source fills 90 BGRA frames at 360x240 with a 30 Hz timeline. This
script emits the same RGB values before H.264 encoding and keeps the Android
fixture in the widely decodable yuv420p profile.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
from pathlib import Path

WIDTH = 360
HEIGHT = 240
FPS = 30
FRAMES = 90


def frame_rgb(frame: int) -> bytes:
    bar_x = frame * (WIDTH - 60) // FRAMES
    out = bytearray(WIDTH * HEIGHT * 3)
    pos = 0
    for y in range(HEIGHT):
        for x in range(WIDTH):
            in_bar = bar_x <= x < bar_x + 60 and 90 < y < 150
            # Swift writes BGRA. The pipe to ffmpeg is RGB, so use the same
            # channel values in display order.
            r = 90 if in_bar else 30 + x // 12
            g = 200 if in_bar else 20
            b = 230 if in_bar else 20 + y // 8
            out[pos : pos + 3] = bytes((r, g, b))
            pos += 3
    return bytes(out)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--manifest", type=Path)
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    expected = [frame_rgb(i) for i in range(FRAMES)]
    command = [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
        "-f", "rawvideo", "-pix_fmt", "rgb24", "-s:v", f"{WIDTH}x{HEIGHT}",
        "-r", str(FPS), "-i", "-", "-frames:v", str(FRAMES),
        "-c:v", "libx264", "-preset", "slow", "-crf", "18",
        "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(args.output),
    ]
    subprocess.run(command, input=b"".join(expected), check=True)
    manifest = {
        "source": "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileArtifacts/MockArtifactSource.swift",
        "source_function": "MockArtifactSource.recordingURL",
        "width": WIDTH,
        "height": HEIGHT,
        "frames": FRAMES,
        "fps": FPS,
        "duration_seconds": FRAMES / FPS,
        "raw_frame_rgb_sha256": [hashlib.sha256(frame).hexdigest() for frame in expected],
        "raw_frame_model": "barX = frame * (width - 60) / 90; x in [barX, barX + 60), y in (90, 150)",
        "encoded_pixel_format": "yuv420p",
        "encoded_codec": "H.264 via libx264",
        "output_sha256": hashlib.sha256(args.output.read_bytes()).hexdigest(),
    }
    if args.manifest:
        args.manifest.write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
