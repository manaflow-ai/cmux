#!/usr/bin/env python3
"""Cut a stretch of a screen recording into the file the frame-rules judge reads (`large_session_frame_rules.py`).

The judge reads `debug.motion record_*`'s scan file: per frame its display time and the pixels of a few kept rows and
columns. A screen recording somebody made of a defect (a movie file) is turned into that same format here, so the
judge's tests go through the reader and the rules the benchmark uses, on pictures of the real defect:

    frame_rules_fixture.py MOVIE OUT.scan.xz --from 24.9 --to 26.2 --crop 2160,0,1936,2304 --width 484 --step 6

  --from/--to   the stretch, in the movie's own seconds
  --crop        x,y,w,h in the movie's pixels (default: the whole frame)
  --width       scale the crop to this width (the height follows)
  --step        keep one row and one column every this many scaled pixels (`large_session_frame_rules.lattice`)
  --rows        extra rows to keep, in scaled pixels (through a thin strip)

A frame's time is its presentation time in the movie. A recording made at a variable rate stores a frame only when the
screen changed, so the gap to the next frame says how many display refreshes a picture stayed (`Film.slots`); the header
carries `refresh_ms` for that and `tolerance: lossy`, because a movie's pixels went through a video codec. Colours keep
their upper five bits: the judge's lossy tolerance is coarser than that, and the file packs several times smaller.

Only the kept lines are stored, never a picture: nothing on the recorded screen can be read back from the file.
Needs ffmpeg and ffprobe on PATH (a developer's tool: the tests read the committed files and need neither).
"""

from __future__ import annotations

import argparse
import json
import lzma
import os
import struct
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from large_session_frame_rules import lattice  # noqa: E402

KEEP_BITS = bytes(v & 0xF8 for v in range(256))


def frame_times(movie: str, start: float, end: float) -> list:
    """The presentation times of the movie's frames inside [start, end], in order."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time", "-of",
                          "csv=p=0", movie], capture_output=True, text=True, check=True).stdout
    times = sorted(float(line.strip().strip(",")) for line in out.splitlines() if line.strip().strip(",") not in ("", "N/A"))
    return [t for t in times if start - 1e-6 <= t <= end + 1e-6]


def cut(movie: str, out: str, start: float, end: float, crop: tuple | None, width: int, step: int, rows: tuple = (),
        columns: tuple = (), refresh_ms: float = 1000.0 / 60.0, source: str = "") -> dict:
    """Write `out` (a .scan, or .scan.xz) from the movie's frames in [start, end]; the header written."""
    times = frame_times(movie, start, end)
    if not times:
        raise SystemExit(f"no frame of {movie} lies in {start}..{end}")
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                            "-of", "csv=p=0", movie], capture_output=True, text=True, check=True).stdout.strip().split(",")
    x, y, w, h = crop or (0, 0, int(probe[0]), int(probe[1]))
    height = max(2, round(h * width / w))
    chain = f"select='between(t,{times[0] - 0.001:.6f},{times[-1] + 0.001:.6f})',crop={w}:{h}:{x}:{y},scale={width}:{height}:flags=area"
    # Seek to a little before the stretch and keep the movie's own timestamps: the filter picks the frames by time.
    raw = subprocess.run(["ffmpeg", "-v", "error", "-ss", f"{max(0.0, times[0] - 2.0):.3f}", "-copyts", "-i", movie, "-vf", chain,
                          "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "bgra", "-"],
                         capture_output=True, check=True).stdout
    size = width * height * 4
    if len(raw) != size * len(times):
        raise SystemExit(f"ffmpeg gave {len(raw) / size:.2f} frames, the movie lists {len(times)} in that stretch")
    kept_rows, kept_columns = lattice(width, height, step, rows, columns)
    head = {"width": width, "height": height, "rows": kept_rows, "columns": kept_columns, "format": "BGRA",
            "time": "float64-le host seconds", "scale": 1.0, "tolerance": "lossy", "refresh_ms": round(refresh_ms, 4),
            "source": source or os.path.basename(movie), "from": start, "to": end, "crop": [x, y, w, h],
            "frames": len(times)}
    opener = lzma.open if out.endswith(".xz") else open
    with opener(out, "wb") as handle:
        handle.write(json.dumps(head).encode() + b"\n")
        for n, t in enumerate(times):
            frame = memoryview(raw)[n * size:(n + 1) * size]
            lines = [bytes(frame[4 * r * width:4 * (r + 1) * width]) for r in kept_rows]
            for c in kept_columns:
                planes = [bytes(frame[4 * c + k::4 * width]) for k in range(4)]
                lines.append(bytes(value for pixel in zip(*planes) for value in pixel))
            handle.write(struct.pack("<d", t) + b"".join(lines).translate(KEEP_BITS))
    return head


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("movie")
    parser.add_argument("out")
    parser.add_argument("--from", dest="start", type=float, required=True)
    parser.add_argument("--to", dest="end", type=float, required=True)
    parser.add_argument("--crop", default="")
    parser.add_argument("--width", type=int, default=512)
    parser.add_argument("--step", type=int, default=8)
    parser.add_argument("--rows", default="")
    parser.add_argument("--columns", default="")
    parser.add_argument("--refresh-ms", type=float, default=1000.0 / 60.0)
    parser.add_argument("--source", default="")
    args = parser.parse_args()
    crop = tuple(int(v) for v in args.crop.split(",")) if args.crop else None
    head = cut(args.movie, args.out, args.start, args.end, crop, args.width, args.step,
               tuple(int(v) for v in args.rows.split(",") if v), tuple(int(v) for v in args.columns.split(",") if v),
               args.refresh_ms, args.source)
    print(json.dumps({**head, "rows": len(head["rows"]), "columns": len(head["columns"]), "bytes": os.path.getsize(args.out)}))


if __name__ == "__main__":
    main()
