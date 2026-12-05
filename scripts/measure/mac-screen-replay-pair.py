#!/usr/bin/env python3
"""Compare default and zoomed windows on one display worker with one signed Nightly and movie."""

import hashlib
import importlib.util
import json
import math
from pathlib import Path
import re
import subprocess
import sys
import tempfile

REPLAY = Path(__file__).with_name("mac-screen-replay-nightly.py")
MARK = "MAC_SCREEN_REPLAY "
PAIR_MARK = "MAC_SCREEN_REPLAY_PAIR "
FRAMES = 120
TIMINGS = ("decode_ms", "present_ms", "decode_present_ms")


def movie_digest(movie):
    digest = hashlib.sha256()
    with movie.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_report(stdout):
    for line in reversed(stdout.splitlines()):
        if line.startswith(MARK):
            report = json.loads(line[len(MARK):])
            if not isinstance(report, dict):
                raise ValueError("replay report is not a JSON object")
            return report
    raise ValueError("no replay report")


def number(value):
    return type(value) in (int, float) and math.isfinite(value)


def window_size(frame):
    if isinstance(frame, str):  # the release state uses NSStringFromRect
        parts = re.fullmatch(r"\{\{[^{}]+\},\s*\{([^,{}]+),\s*([^{}]+)\}\}", frame)
        if parts is None:
            raise ValueError("unreadable window frame")
        width, height = map(float, parts.groups())
    elif isinstance(frame, dict):
        width, height = frame.get("width"), frame.get("height")
    else:
        raise ValueError("missing window frame")
    if not all(number(side) and side > 0 for side in (width, height)):
        raise ValueError("window frame has no positive size")
    return width, height


def measured_side(report, build, mode):
    if report.get("ok") is not True:
        raise ValueError(f"{mode} replay failed: {report.get('error', 'no successful measurement')}")
    if report.get("nightly_build") != build or not report.get("nightly_commit"):
        raise ValueError(f"{mode} replay did not identify the requested Nightly")
    frames = report.get("frames_presented")
    if report.get("window_on_primary_display") is not True or type(frames) is not int or frames < FRAMES:
        raise ValueError(f"{mode} replay did not present {FRAMES} frames on the primary display")
    window = report.get("window") or {}
    if window.get("mode") != mode or (mode == "zoomed" and (window.get("zoom") or {}).get("exit") != 0):
        raise ValueError(f"{mode} replay did not apply the requested window mode")
    tab = report.get("tab")
    matches = [row.get("window_frame_points") for row in window.get("frames", [])
               if isinstance(row, dict) and tab and row.get("tab") == tab]
    if len(matches) != 1:
        raise ValueError(f"{mode} replay has no unique frame for the measured tab")
    frame = matches[0]
    width, height = window_size(frame)
    medians = {}
    for name in TIMINGS:
        cell = report.get(name) or {}
        median = cell.get("p50")
        count = cell.get("count")
        if type(count) is not int or count < FRAMES or not number(median) or median < 0:
            raise ValueError(f"{mode} replay has no valid {name} median over {FRAMES} frames")
        medians[name] = median
    return {"window_frame_points": frame, "window_area_points": width * height,
            "frames_presented": frames, "stage_p50_ms": medians}


def run_pair(build, movie):
    sides = {}
    commits = set()
    for mode in ("default", "zoomed"):
        step = subprocess.run(
            [sys.executable, str(REPLAY), f"build={build}", f"movie={movie}", f"frames={FRAMES}", f"window={mode}"],
            stdout=subprocess.PIPE, text=True, check=False,
        )
        print(step.stdout, end="", flush=True)
        report = read_report(step.stdout)
        sides[mode] = measured_side(report, build, mode)
        if step.returncode:
            raise ValueError(f"{mode} replay exited {step.returncode} after writing its measurement")
        commits.add(report["nightly_commit"])
    if len(commits) != 1:
        raise ValueError("the window modes measured different Nightly commits")
    if sides["zoomed"]["window_area_points"] <= sides["default"]["window_area_points"]:
        raise ValueError("zoom did not increase the measured window area")
    return {"ok": True, "nightly_build": build, "nightly_commit": commits.pop(),
            "movie_sha256": movie_digest(movie), **sides}


def main(argv):
    try:
        if len(argv) != 1 or not re.fullmatch(r"build=[0-9]+", argv[0]):
            raise ValueError("expected build=NUMBER from the signed arm64 feed")
        spec = importlib.util.spec_from_file_location("mac_screen_replay_nightly", REPLAY)
        replay = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(replay)
        with tempfile.TemporaryDirectory(prefix="mac-screen-replay-pair-") as work:
            report = run_pair(argv[0].split("=", 1)[1], replay.make_movie(Path(work)))
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        report = {"ok": False, "error": str(error)}
    print(PAIR_MARK + json.dumps(report, sort_keys=True), flush=True)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
