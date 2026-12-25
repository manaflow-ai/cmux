"""make-gif-mem: peak memory footprint of scripts/cmux-next/media/make-gif.swift, the GIF every fleet look makes.

Wraps scripts/measure/make-gif-mem.sh: it builds a synthetic clip of SECONDS (default 60) at 1440x900, turns it
into a GIF at the look's 50 fps and 720 px (look_flow.py GIF_FPS, GIF_WIDTH) under `/usr/bin/time -l`, and reads
the GIF back. Lines it prints:

  make-gif-peak-footprint-bytes N
  make-gif-max-rss-bytes N
  make-gif-seconds N
  make-gif-gif-bytes N
  make-gif-mem: frames=N delay=D loop=L size=WxH last_frame_decodes=true last_frame_mean_abs_diff=X

Rows (better = lower): peak_footprint (MB), max_rss (MB), seconds (s), gif_size (MB), last_frame_diff (%, mean absolute RGB difference of the last composed frame from the clip); frames (count, none).
"""
from __future__ import annotations

import re
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context

HARNESS = "scripts/measure/make-gif-mem.sh"
REPORT = ".build/make-gif-mem/report.txt"
NUMBER = re.compile(r"^make-gif-(peak-footprint-bytes|max-rss-bytes|seconds|gif-bytes) (\d+)$", re.M)
CHECK = re.compile(r"^make-gif-mem: frames=(\d+) ", re.M)
DIFF = re.compile(r"^make-gif-mem: frames=.* last_frame_mean_abs_diff=([0-9.]+)", re.M)
MB = 1 << 20


class MakeGifMem(Bench):
    name = "make-gif-mem"
    summary = "Peak footprint of the look's MP4-to-GIF step (media/make-gif.swift) on a synthetic clip"
    units = "MB, s, count"
    owner = "looks (media/make-gif.swift)"
    hosts = ("fleet",)
    harness = HARNESS
    version = "2"
    thresholds = {"peak_footprint": 15.0, "max_rss": 15.0, "seconds": 25.0, "gif_size": 5.0, "last_frame_diff": 25.0}

    def run(self, ctx: Context) -> None:
        sha = ctx.build.get("sha")
        if not sha:
            raise BenchError("make-gif-mem needs --build SHA: the make-gif.swift it measures is the commit's")
        # An isolated step on a display worker, where looks make their GIFs, so neighbours do not skew the peak.
        result = ctx.fleet_step(self.harness, [ctx.arg("seconds", "60") or "60"], REPORT, step_class="isolated",
                                labels=(), measurement=False, ref=sha, timeout=1800, display=True)
        if result.exit_code:
            raise BenchError(f"make-gif-mem failed on fleet job {result.job_id}: {result.log_path}")
        ctx.host.update({"role": "fleet", "name": result.worker})
        self.ingest(ctx, result.log_path)

    def ingest(self, ctx: Context, path: Path) -> None:
        text = Path(path).read_text(errors="replace")
        found = {k: int(v) for k, v in NUMBER.findall(text)}
        frames = CHECK.findall(text)
        if "peak-footprint-bytes" not in found or not frames:
            raise BenchError(f"{path}: no make-gif-peak-footprint-bytes or GIF read-back line")
        ctx.row("peak_footprint", found["peak-footprint-bytes"] / MB, "MB")
        if "max-rss-bytes" in found:
            ctx.row("max_rss", found["max-rss-bytes"] / MB, "MB")
        if "seconds" in found:
            ctx.row("seconds", found["seconds"], "s")
        if "gif-bytes" in found:
            ctx.row("gif_size", found["gif-bytes"] / MB, "MB")
        ctx.row("frames", int(frames[-1]), "count", better="none")
        diff = DIFF.findall(text)
        if diff:
            ctx.row("last_frame_diff", float(diff[-1]) * 100 / 255, "%")


BENCH = MakeGifMem()
