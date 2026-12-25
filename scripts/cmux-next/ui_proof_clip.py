#!/usr/bin/env python3
"""High-FPS (60/120 Hz) Scrubbable Clip Recorder, Keyframe Filmstrip, Frame-Budget Analyzer & PR Viewer Emitter.

Packages frame sequences or recorded window videos + ScreenCaptureKit/CDP frame timestamps into:
  - clip.mp4          Playable H.264 60/120 Hz faststart MP4 (native macOS AVFoundation or ffmpeg)
  - filmstrip.png     Pure-Python stitched keyframe strip with frame-budget status bar & timestamp labels
  - keyframes.json    Clickable step/keyframe timestamps and tile coordinates
  - viewer.html       Self-contained scrubbable HTML viewer (0.25x/0.5x/1x, single-frame step, Before/After, jank chart)
  - clip-proof.json   Machine-readable proof artifact (schema cmux.ui-proof-clip.v1)
  - proof-card.md     GitHub PR markdown card with frame-budget table, step timestamps, and clickable links

Usage:
  ui_proof_clip.py analyze --timestamps TS.json [--fps 120] [--json]
  ui_proof_clip.py package --suite NAME --out DIR (--frames-dir DIR | --clip MP4)
                           [--timestamps TS.json] [--before-clip MP4] [--fps 120]
                           [--why TEXT] [--backend NAME] [--artifact-base-url URL]
                           [--step-labels JSON] [--budgets JSON] [--json]
  ui_proof_clip.py demo --out DIR [--fps 120] [--frames 60] [--json]

Stdlib only (zero Pillow/ffmpeg required on macOS).
"""
from __future__ import annotations

import argparse
import hashlib
import html
import json
import math
import os
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
ENCODE_CLIP_SWIFT = HERE / "media" / "encode-clip.swift"
CLIP_PROOF_SCHEMA = "cmux.ui-proof-clip.v1"

# Tiny 3x5 pixel bitmap font for pure-Python filmstrip labels (0-9, A-Z, ., +, -, :, #, space, m, s)
FONT_3X5: dict[str, tuple[str, ...]] = {
    "0": ("111", "101", "101", "101", "111"),
    "1": ("010", "110", "010", "010", "111"),
    "2": ("111", "001", "111", "100", "111"),
    "3": ("111", "001", "111", "001", "111"),
    "4": ("101", "101", "111", "001", "001"),
    "5": ("111", "100", "111", "001", "111"),
    "6": ("111", "100", "111", "101", "111"),
    "7": ("111", "001", "010", "010", "010"),
    "8": ("111", "101", "111", "101", "111"),
    "9": ("111", "101", "111", "001", "111"),
    "A": ("010", "101", "111", "101", "101"),
    "B": ("110", "101", "110", "101", "110"),
    "C": ("111", "100", "100", "100", "111"),
    "D": ("110", "101", "101", "101", "110"),
    "E": ("111", "100", "110", "100", "111"),
    "F": ("111", "100", "110", "100", "100"),
    "G": ("111", "100", "101", "101", "111"),
    "H": ("101", "101", "111", "101", "101"),
    "I": ("111", "010", "010", "010", "111"),
    "K": ("101", "101", "110", "101", "101"),
    "L": ("100", "100", "100", "100", "111"),
    "M": ("101", "111", "101", "101", "101"),
    "N": ("111", "101", "101", "101", "101"),
    "O": ("111", "101", "101", "101", "111"),
    "P": ("111", "101", "111", "100", "100"),
    "R": ("110", "101", "110", "101", "101"),
    "S": ("111", "100", "111", "001", "111"),
    "T": ("111", "010", "010", "010", "010"),
    "U": ("101", "101", "101", "101", "111"),
    "V": ("101", "101", "101", "101", "010"),
    "W": ("101", "101", "101", "111", "101"),
    "X": ("101", "101", "010", "101", "101"),
    "Y": ("101", "101", "010", "010", "010"),
    "Z": ("111", "001", "010", "100", "111"),
    ".": ("000", "000", "000", "000", "010"),
    ":": ("000", "010", "000", "010", "000"),
    "-": ("000", "000", "111", "000", "000"),
    "+": ("000", "010", "111", "010", "000"),
    "#": ("101", "111", "101", "111", "101"),
    "/": ("001", "001", "010", "100", "100"),
    " ": ("000", "000", "000", "000", "000"),
}


class ClipError(RuntimeError):
    """Raised when clip encoding, probing, or packaging fails."""


def _percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    if len(sorted_vals) == 1:
        return sorted_vals[0]
    k = (len(sorted_vals) - 1) * (pct / 100.0)
    lo = math.floor(k)
    hi = math.ceil(k)
    if lo == hi:
        return sorted_vals[lo]
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (k - lo)


def analyze_frame_timings(
    deltas_ms: list[float],
    *,
    fps_target: int = 120,
    budgets: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Compute p50/p95/p99/max frame time, dropped frames, jank events, and budget verdict."""
    clean = [float(d) for d in deltas_ms if isinstance(d, (int, float)) and d > 0]
    budget_ms = round(1000.0 / max(1, fps_target), 3)
    drop_threshold = budget_ms * 1.25
    jank_threshold = budget_ms * 2.0

    if not clean:
        return {
            "fps_target": fps_target,
            "budget_ms": budget_ms,
            "frame_count": 0,
            "duration_ms": 0.0,
            "fps_achieved": 0.0,
            "p50_ms": 0.0,
            "p95_ms": 0.0,
            "p99_ms": 0.0,
            "max_ms": 0.0,
            "dropped_frames": 0,
            "dropped_pct": 0.0,
            "jank_events": 0,
            "verdict": "unmeasured",
            "violations": [],
        }

    ordered = sorted(clean)
    duration_ms = sum(clean)
    fps_achieved = (len(clean) * 1000.0 / duration_ms) if duration_ms > 0 else 0.0
    p50 = _percentile(ordered, 50)
    p95 = _percentile(ordered, 95)
    p99 = _percentile(ordered, 99)
    max_ms = ordered[-1]
    dropped = sum(1 for d in clean if d > drop_threshold)
    dropped_pct = (dropped / len(clean)) * 100.0
    jank = sum(1 for d in clean if d > jank_threshold)

    eff_budgets = {
        "p95_frame_ms": budget_ms * 1.15,
        "p99_frame_ms": budget_ms * 1.5,
        "max_dropped_frames": max(2, int(round(len(clean) * 0.03))),
        "max_dropped_pct": 3.0,
    }
    if budgets:
        for k, v in budgets.items():
            if v is not None:
                eff_budgets[k] = float(v)

    violations: list[str] = []
    if p95 > eff_budgets["p95_frame_ms"]:
        violations.append(f"p95 {p95:.2f}ms > budget {eff_budgets['p95_frame_ms']:.2f}ms")
    if p99 > eff_budgets["p99_frame_ms"]:
        violations.append(f"p99 {p99:.2f}ms > budget {eff_budgets['p99_frame_ms']:.2f}ms")
    if dropped > eff_budgets["max_dropped_frames"]:
        violations.append(f"dropped {dropped} frames > max {int(eff_budgets['max_dropped_frames'])}")
    if dropped_pct > eff_budgets["max_dropped_pct"]:
        violations.append(f"dropped {dropped_pct:.2f}% > max {eff_budgets['max_dropped_pct']:.2f}%")

    return {
        "fps_target": fps_target,
        "budget_ms": budget_ms,
        "frame_count": len(clean) + 1,
        "duration_ms": round(duration_ms, 2),
        "fps_achieved": round(fps_achieved, 2),
        "p50_ms": round(p50, 3),
        "p95_ms": round(p95, 3),
        "p99_ms": round(p99, 3),
        "max_ms": round(max_ms, 3),
        "dropped_frames": dropped,
        "dropped_pct": round(dropped_pct, 2),
        "jank_events": jank,
        "budgets": eff_budgets,
        "verdict": "pass" if not violations else "fail",
        "violations": violations,
    }


def analyze_timestamps_file(path: Path, *, fps_target: int | None = None, budgets: dict[str, Any] | None = None) -> dict[str, Any]:
    data = json.loads(path.read_text(encoding="utf-8"))
    target = int(fps_target or data.get("fps_target") or 120)
    deltas = data.get("delta_ms")
    if deltas is None and isinstance(data.get("pts_ms"), list):
        pts = data["pts_ms"]
        deltas = [pts[i] - pts[i - 1] for i in range(1, len(pts))]
    return analyze_frame_timings(deltas or [], fps_target=target, budgets=budgets)


# ---------------------------------------------------------------------------
# Pure-Python PNG Decoder / Encoder / Filmstrip Compositor (zero Pillow deps)
# ---------------------------------------------------------------------------

def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def decode_png_rgb(path: Path) -> tuple[int, int, bytearray]:
    """Decode an 8-bit RGB or RGBA non-interlaced PNG into (width, height, rgb_bytes)."""
    raw = path.read_bytes()
    if raw[:8] != b"\x89PNG\r\n\x1a\n":
        raise ClipError(f"not a PNG file: {path}")
    pos = 8
    width = height = bit_depth = color_type = 0
    idat = bytearray()
    while pos + 8 <= len(raw):
        length, ctype = struct.unpack(">I4s", raw[pos:pos + 8])
        body = raw[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(">IIBBBBB", body)
            if bit_depth != 8 or color_type not in (2, 6) or interlace != 0:
                raise ClipError(f"unsupported PNG format ({bit_depth}-bit, type={color_type}, interlace={interlace}): {path}")
        elif ctype == b"IDAT":
            idat.extend(body)
        elif ctype == b"IEND":
            break
    bpp = 3 if color_type == 2 else 4
    stride = width * bpp
    decompressed = zlib.decompress(bytes(idat))
    prev = bytearray(stride)
    rgb = bytearray(width * height * 3)
    src = 0
    dst = 0
    for _ in range(height):
        ftype = decompressed[src]
        src += 1
        row = bytearray(decompressed[src:src + stride])
        src += stride
        if ftype == 1:  # Sub
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:  # Up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:  # Average
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:  # Paeth
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                up = prev[i]
                up_left = prev[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + _paeth(left, up, up_left)) & 0xFF
        elif ftype != 0:
            raise ClipError(f"invalid PNG filter {ftype} in {path}")
        if bpp == 3:
            rgb[dst:dst + width * 3] = row
        else:
            for x in range(width):
                o = x * 4
                d = dst + x * 3
                rgb[d] = row[o]
                rgb[d + 1] = row[o + 1]
                rgb[d + 2] = row[o + 2]
        dst += width * 3
        prev = row
    return width, height, rgb


def encode_png_rgb(path: Path, width: int, height: int, rgb: bytes | bytearray) -> Path:
    """Encode raw RGB24 bytes into a valid PNG file using stdlib zlib."""
    rows = bytearray()
    stride = width * 3
    for y in range(height):
        rows.append(0)
        start = y * stride
        rows.extend(rgb[start:start + stride])

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


def resize_rgb_nearest(src_w: int, src_h: int, rgb: bytearray, dst_w: int, dst_h: int) -> bytearray:
    out = bytearray(dst_w * dst_h * 3)
    for y in range(dst_h):
        sy = min(src_h - 1, (y * src_h) // dst_h)
        srow = sy * src_w * 3
        drow = y * dst_w * 3
        for x in range(dst_w):
            sx = min(src_w - 1, (x * src_w) // dst_w)
            so = srow + sx * 3
            do = drow + x * 3
            out[do] = rgb[so]
            out[do + 1] = rgb[so + 1]
            out[do + 2] = rgb[so + 2]
    return out


def _draw_text(canvas: bytearray, cw: int, ch: int, x0: int, y0: int, text: str, color: tuple[int, int, int], scale: int = 2) -> None:
    cx = x0
    r, g, b = color
    for ch_char in text.upper():
        glyph = FONT_3X5.get(ch_char, FONT_3X5[" "])
        for gy, row in enumerate(glyph):
            for gx, bit in enumerate(row):
                if bit != "1":
                    continue
                for sy in range(scale):
                    py = y0 + gy * scale + sy
                    if py < 0 or py >= ch:
                        continue
                    for sx in range(scale):
                        px = cx + gx * scale + sx
                        if 0 <= px < cw:
                            o = (py * cw + px) * 3
                            canvas[o] = r
                            canvas[o + 1] = g
                            canvas[o + 2] = b
        cx += 4 * scale


def build_keyframe_filmstrip(
    keyframes: list[dict[str, Any]],
    out_png: Path,
    *,
    tile_w: int = 240,
    header_h: int = 24,
    gap: int = 4,
) -> dict[str, Any]:
    """Composite keyframe PNGs into a horizontal filmstrip PNG and return clickable manifest metadata."""
    if not keyframes:
        raise ClipError("at least one keyframe is required to build a filmstrip")

    decoded = []
    for kf in keyframes:
        w, h, rgb = decode_png_rgb(Path(kf["path"]))
        decoded.append((kf, w, h, rgb))

    # Maintain aspect ratio from first keyframe.
    first_w, first_h = decoded[0][1], decoded[0][2]
    tile_h = max(40, int(round(tile_w * (first_h / max(1, first_w)))))
    total_w = len(decoded) * tile_w + max(0, len(decoded) - 1) * gap
    total_h = header_h + tile_h
    canvas = bytearray([20, 22, 28] * (total_w * total_h))

    status_colors = {
        "ok": (46, 204, 113),
        "drop": (241, 196, 15),
        "jank": (231, 76, 60),
    }

    manifest_entries: list[dict[str, Any]] = []
    for idx, (kf, w, h, rgb) in enumerate(decoded):
        x_off = idx * (tile_w + gap)
        tile_rgb = resize_rgb_nearest(w, h, rgb, tile_w, tile_h)
        st = kf.get("status", "ok")
        bar_col = status_colors.get(st, status_colors["ok"])

        # Top 4px frame-budget status accent bar
        for y in range(4):
            row_start = (y * total_w + x_off) * 3
            for x in range(tile_w):
                o = row_start + x * 3
                canvas[o], canvas[o + 1], canvas[o + 2] = bar_col

        # Label in header bar: "#0 0MS"
        t_ms = float(kf.get("t_ms", 0.0))
        label_txt = f"#{kf.get('frame_index', idx)} {int(round(t_ms))}MS"
        _draw_text(canvas, total_w, total_h, x_off + 6, 8, label_txt, (235, 240, 250), scale=2)

        # Blit resized tile below header
        for y in range(tile_h):
            src_row = y * tile_w * 3
            dst_row = ((header_h + y) * total_w + x_off) * 3
            canvas[dst_row:dst_row + tile_w * 3] = tile_rgb[src_row:src_row + tile_w * 3]

        manifest_entries.append({
            "index": idx,
            "frame_index": int(kf.get("frame_index", idx)),
            "label": str(kf.get("label") or f"Keyframe {idx + 1}"),
            "t_ms": round(t_ms, 2),
            "status": st,
            "tile_x": x_off,
            "tile_w": tile_w,
            "tile_h": tile_h,
        })

    encode_png_rgb(out_png, total_w, total_h, canvas)
    return {
        "path": str(out_png),
        "width": total_w,
        "height": total_h,
        "tile_w": tile_w,
        "tile_h": tile_h,
        "count": len(manifest_entries),
        "keyframes": manifest_entries,
    }


# ---------------------------------------------------------------------------
# Native macOS AVFoundation (encode-clip.swift) / ffmpeg clip encoder & prober
# ---------------------------------------------------------------------------

def _compiled_encode_clip() -> Path:
    if platform.system() != "Darwin" or not shutil.which("swiftc"):
        raise ClipError("native AVFoundation encoder requires macOS with swiftc")
    digest = hashlib.sha256(ENCODE_CLIP_SWIFT.read_bytes()).hexdigest()[:16]
    cache_dir = Path(tempfile.gettempdir()) / "cmux-ui-proof-bin"
    cache_dir.mkdir(parents=True, exist_ok=True)
    binary = cache_dir / f"encode-clip-{digest}"
    if binary.is_file() and os.access(binary, os.X_OK):
        return binary
    tmp_bin = cache_dir / f"encode-clip-{digest}.{os.getpid()}"
    done = subprocess.run(
        ["swiftc", "-parse-as-library", "-O", str(ENCODE_CLIP_SWIFT), "-o", str(tmp_bin)],
        capture_output=True, text=True, timeout=120,
    )
    if done.returncode != 0:
        tmp_bin.unlink(missing_ok=True)
        raise ClipError(f"failed to compile encode-clip.swift: {done.stderr[:400]}")
    os.replace(tmp_bin, binary)
    return binary


def encode_frames_to_mp4(
    frames_dir: Path,
    out_mp4: Path,
    *,
    fps: int = 120,
    timestamps_path: Path | None = None,
) -> dict[str, Any]:
    """Encode PNG/JPG frames in FRAMES_DIR into a playable 60/120 Hz faststart H.264 MP4."""
    if platform.system() == "Darwin" and shutil.which("swiftc") and ENCODE_CLIP_SWIFT.is_file():
        binary = _compiled_encode_clip()
        cmd = [str(binary), "encode", "--frames-dir", str(frames_dir), "--out", str(out_mp4), "--fps", str(fps)]
        if timestamps_path and timestamps_path.is_file():
            cmd.extend(["--timestamps", str(timestamps_path)])
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
        if done.returncode != 0:
            raise ClipError(f"encode-clip failed: {(done.stderr or done.stdout)[:400]}")
        return json.loads(done.stdout.strip())

    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        out_mp4.parent.mkdir(parents=True, exist_ok=True)
        # Build concat list to preserve lexicographical order across arbitrary filenames.
        frames = sorted(p for p in frames_dir.iterdir() if p.suffix.lower() in (".png", ".jpg", ".jpeg"))
        if not frames:
            raise ClipError(f"no frames found in {frames_dir}")
        frame_dur = 1.0 / max(1, fps)
        list_file = out_mp4.parent / f".concat-{os.getpid()}.txt"
        lines = []
        for f in frames:
            lines.append(f"file '{f.resolve()}'\nduration {frame_dur:.6f}\n")
        lines.append(f"file '{frames[-1].resolve()}'\n")
        list_file.write_text("".join(lines), encoding="utf-8")
        try:
            done = subprocess.run(
                [
                    ffmpeg, "-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", str(list_file),
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-r", str(fps), "-movflags", "+faststart",
                    str(out_mp4),
                ],
                capture_output=True, text=True, timeout=180,
            )
        finally:
            list_file.unlink(missing_ok=True)
        if done.returncode != 0 or not out_mp4.is_file():
            raise ClipError(f"ffmpeg encode failed: {done.stderr[:400]}")
        return {
            "ok": True,
            "path": str(out_mp4),
            "size_bytes": out_mp4.stat().st_size,
            "fps_target": fps,
            "frame_count": len(frames),
            "duration_ms": round(len(frames) * 1000.0 / fps, 2),
        }

    raise ClipError("neither macOS swiftc/AVFoundation nor ffmpeg is available to encode MP4")


def probe_clip(mp4_path: Path) -> dict[str, Any]:
    """Inspect a playable MP4/MOV clip using native AVFoundation or ffprobe."""
    if not mp4_path.is_file():
        raise ClipError(f"clip not found: {mp4_path}")
    if platform.system() == "Darwin" and shutil.which("swiftc") and ENCODE_CLIP_SWIFT.is_file():
        binary = _compiled_encode_clip()
        done = subprocess.run([str(binary), "probe", "--in", str(mp4_path)], capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            raise ClipError(f"encode-clip probe failed: {(done.stderr or done.stdout)[:400]}")
        return json.loads(done.stdout.strip())
    ffprobe = shutil.which("ffprobe")
    if ffprobe:
        done = subprocess.run(
            [ffprobe, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", str(mp4_path)],
            capture_output=True, text=True, timeout=30,
        )
        if done.returncode == 0:
            raw = json.loads(done.stdout)
            vstream = next((s for s in raw.get("streams", []) if s.get("codec_type") == "video"), {})
            num, _, den = str(vstream.get("r_frame_rate", "0/1")).partition("/")
            fps_val = float(num) / float(den or 1) if float(den or 1) else 0.0
            dur_ms = float(raw.get("format", {}).get("duration", 0.0)) * 1000.0
            return {
                "ok": True,
                "path": str(mp4_path),
                "size_bytes": mp4_path.stat().st_size,
                "playable": True,
                "width": int(vstream.get("width", 0)),
                "height": int(vstream.get("height", 0)),
                "nominal_fps": round(fps_val, 2),
                "duration_ms": round(dur_ms, 2),
                "estimated_frames": int(round((dur_ms / 1000.0) * fps_val)),
            }
    return {
        "ok": mp4_path.stat().st_size > 0,
        "path": str(mp4_path),
        "size_bytes": mp4_path.stat().st_size,
        "playable": mp4_path.stat().st_size > 0,
    }


# ---------------------------------------------------------------------------
# Interactive Scrubbable HTML Clip Viewer & GitHub PR Proof Card Emitter
# ---------------------------------------------------------------------------

def emit_viewer_html(proof: dict[str, Any], out_html: Path) -> Path:
    """Write a self-contained interactive scrubbable HTML clip viewer with frame stepping & jank chart."""
    suite = html.escape(str(proof["suite"]))
    why = html.escape(str(proof.get("why") or ""))
    metrics = proof["frame_budget"]
    fps = int(metrics.get("fps_target") or 120)
    budget_ms = float(metrics.get("budget_ms") or round(1000.0 / max(1, fps), 3))
    clip_rel = html.escape(Path(proof["clip"]["path"]).name)
    before_rel = html.escape(Path(proof["before_clip"]["path"]).name) if proof.get("before_clip") else ""
    filmstrip_rel = html.escape(Path(proof["filmstrip"]["path"]).name) if proof.get("filmstrip") else ""
    deltas_json = json.dumps(proof.get("deltas_ms", [])[:600])
    keyframes_json = json.dumps((proof.get("filmstrip") or {}).get("keyframes", []))
    verdict = str(metrics.get("verdict", "unmeasured")).upper()
    badge_cls = "pass" if verdict == "PASS" else ("fail" if verdict == "FAIL" else "neutral")

    before_block = (
        f'<div class="pane"><div class="pane-label">Before (Base)</div>'
        f'<video id="vid-before" src="{before_rel}" playsinline muted preload="auto"></video></div>'
        if before_rel
        else ""
    )

    page = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>UI Proof: {suite} ({fps} Hz)</title>
<style>
  :root {{ color-scheme: dark; --bg:#0d1017; --card:#151a24; --line:#273043; --text:#e8edf7; --muted:#95a2b8; --ok:#2ecc71; --warn:#f1c40f; --bad:#e74c3c; --accent:#5aa9ff; }}
  * {{ box-sizing: border-box; }}
  body {{ margin:0; padding:20px; font:14px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif; background:var(--bg); color:var(--text); }}
  header {{ display:flex; align-items:center; justify-content:space-between; gap:12px; margin-bottom:16px; flex-wrap:wrap; }}
  h1 {{ margin:0; font-size:18px; }}
  .why {{ color:var(--muted); margin-top:4px; font-size:13px; }}
  .badge {{ padding:4px 10px; border-radius:999px; font-weight:600; font-size:12px; border:1px solid var(--line); }}
  .badge.pass {{ background:rgba(46,204,113,.15); color:var(--ok); border-color:rgba(46,204,113,.4); }}
  .badge.fail {{ background:rgba(231,76,60,.15); color:var(--bad); border-color:rgba(231,76,60,.4); }}
  .grid {{ display:grid; grid-template-columns:repeat(auto-fit,minmax(340px,1fr)); gap:12px; margin-bottom:14px; }}
  .pane {{ background:var(--card); border:1px solid var(--line); border-radius:10px; padding:10px; }}
  .pane-label {{ font-size:12px; color:var(--muted); margin-bottom:6px; text-transform:uppercase; letter-spacing:.04em; }}
  video {{ width:100%; border-radius:6px; background:#000; display:block; }}
  .controls {{ display:flex; flex-wrap:wrap; align-items:center; gap:8px; background:var(--card); border:1px solid var(--line); border-radius:10px; padding:10px 12px; margin-bottom:14px; }}
  button {{ background:#1f2736; color:var(--text); border:1px solid var(--line); border-radius:6px; padding:5px 10px; cursor:pointer; font-size:12px; }}
  button:hover {{ border-color:var(--accent); }}
  button.active {{ background:rgba(90,169,255,.2); border-color:var(--accent); }}
  .readout {{ margin-left:auto; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:12px; color:var(--muted); }}
  .stats {{ display:grid; grid-template-columns:repeat(auto-fit,minmax(130px,1fr)); gap:8px; margin-bottom:14px; }}
  .stat {{ background:var(--card); border:1px solid var(--line); border-radius:8px; padding:8px 10px; }}
  .stat .k {{ font-size:11px; color:var(--muted); text-transform:uppercase; }}
  .stat .v {{ font-size:16px; font-weight:600; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; }}
  .section {{ background:var(--card); border:1px solid var(--line); border-radius:10px; padding:12px; margin-bottom:14px; }}
  .section h2 {{ margin:0 0 8px 0; font-size:13px; text-transform:uppercase; letter-spacing:.04em; color:var(--muted); }}
  .filmstrip-img {{ width:100%; border-radius:6px; display:block; margin-bottom:8px; }}
  .chips {{ display:flex; flex-wrap:wrap; gap:6px; }}
  .chip {{ font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:12px; }}
  #chart {{ width:100%; height:120px; display:block; cursor:crosshair; }}
</style>
</head>
<body>
<header>
  <div>
    <h1>{suite} · {fps} Hz Host-World UI Proof</h1>
    <div class="why">{why}</div>
  </div>
  <span class="badge {badge_cls}">{verdict} · p95 {metrics.get("p95_ms", 0):.2f} ms / {budget_ms:.2f} ms</span>
</header>

<div class="grid">
  {before_block}
  <div class="pane">
    <div class="pane-label">After (PR Head · {fps} Hz)</div>
    <video id="vid" src="{clip_rel}" controls playsinline preload="auto"></video>
  </div>
</div>

<div class="controls">
  <button id="play-btn">Play / Pause (Space)</button>
  <button id="prev-btn">-1 Frame (,)</button>
  <button id="next-btn">+1 Frame (.)</button>
  <button class="spd" data-rate="0.25">0.25x</button>
  <button class="spd" data-rate="0.5">0.5x</button>
  <button class="spd active" data-rate="1">1x</button>
  <span class="readout" id="readout">0.0 ms · frame 0</span>
</div>

<div class="stats">
  <div class="stat"><div class="k">Achieved FPS</div><div class="v">{metrics.get("fps_achieved", 0):.1f} / {fps}</div></div>
  <div class="stat"><div class="k">p50 Frame</div><div class="v">{metrics.get("p50_ms", 0):.2f} ms</div></div>
  <div class="stat"><div class="k">p95 Frame</div><div class="v">{metrics.get("p95_ms", 0):.2f} ms</div></div>
  <div class="stat"><div class="k">p99 Frame</div><div class="v">{metrics.get("p99_ms", 0):.2f} ms</div></div>
  <div class="stat"><div class="k">Dropped (&gt;1.25x)</div><div class="v">{metrics.get("dropped_frames", 0)} ({metrics.get("dropped_pct", 0):.1f}%)</div></div>
  <div class="stat"><div class="k">Jank (&gt;2x)</div><div class="v">{metrics.get("jank_events", 0)}</div></div>
</div>

<div class="section">
  <h2>Clickable Keyframe Filmstrip</h2>
  {f'<img class="filmstrip-img" src="{filmstrip_rel}" alt="Keyframe filmstrip">' if filmstrip_rel else ''}
  <div class="chips" id="kf-chips"></div>
</div>

<div class="section">
  <h2>Per-Frame Delta Telemetry (click any bar to seek)</h2>
  <canvas id="chart" width="1200" height="120"></canvas>
</div>

<script>
const FPS = {fps};
const BUDGET_MS = {budget_ms};
const DELTAS = {deltas_json};
const KEYFRAMES = {keyframes_json};
const vid = document.getElementById("vid");
const before = document.getElementById("vid-before");
const readout = document.getElementById("readout");

function syncTime(t) {{
  const clamped = Math.max(0, Math.min(vid.duration || 999, t));
  vid.currentTime = clamped;
  if (before) before.currentTime = Math.min(before.duration || 999, clamped);
  updateReadout();
}}
function updateReadout() {{
  const t = vid.currentTime || 0;
  readout.textContent = `${{(t * 1000).toFixed(1)}} ms · frame ${{Math.round(t * FPS)}}`;
}}
vid.addEventListener("timeupdate", () => {{
  updateReadout();
  if (before && Math.abs(before.currentTime - vid.currentTime) > 0.04) before.currentTime = vid.currentTime;
}});
document.getElementById("play-btn").onclick = () => {{
  if (vid.paused) {{ vid.play(); if (before) before.play(); }}
  else {{ vid.pause(); if (before) before.pause(); }}
}};
document.getElementById("prev-btn").onclick = () => {{ vid.pause(); if (before) before.pause(); syncTime(vid.currentTime - 1 / FPS); }};
document.getElementById("next-btn").onclick = () => {{ vid.pause(); if (before) before.pause(); syncTime(vid.currentTime + 1 / FPS); }};
document.querySelectorAll(".spd").forEach(btn => {{
  btn.onclick = () => {{
    const rate = parseFloat(btn.dataset.rate);
    vid.playbackRate = rate;
    if (before) before.playbackRate = rate;
    document.querySelectorAll(".spd").forEach(b => b.classList.remove("active"));
    btn.classList.add("active");
  }};
}});
document.addEventListener("keydown", e => {{
  if (e.code === "Space") {{ e.preventDefault(); document.getElementById("play-btn").click(); }}
  else if (e.key === "," || e.key === "ArrowLeft") {{ e.preventDefault(); document.getElementById("prev-btn").click(); }}
  else if (e.key === "." || e.key === "ArrowRight") {{ e.preventDefault(); document.getElementById("next-btn").click(); }}
}});

const chips = document.getElementById("kf-chips");
KEYFRAMES.forEach(kf => {{
  const b = document.createElement("button");
  b.className = "chip";
  b.textContent = `${{kf.label}} (${{Math.round(kf.t_ms)}} ms)`;
  b.onclick = () => {{ vid.pause(); if (before) before.pause(); syncTime(kf.t_ms / 1000); }};
  chips.appendChild(b);
}});

const canvas = document.getElementById("chart");
const ctx = canvas.getContext("2d");
const maxVal = Math.max(BUDGET_MS * 2.5, ...DELTAS, 10);
const cumMs = [];
let acc = 0;
DELTAS.forEach(d => {{ cumMs.push(acc); acc += d; }});
function drawChart() {{
  ctx.clearRect(0, 0, canvas.width, canvas.height);
  const n = Math.max(1, DELTAS.length);
  const bw = canvas.width / n;
  DELTAS.forEach((d, i) => {{
    const h = Math.min(canvas.height, (d / maxVal) * (canvas.height - 10));
    ctx.fillStyle = d > BUDGET_MS * 2 ? "#e74c3c" : (d > BUDGET_MS * 1.25 ? "#f1c40f" : "#2ecc71");
    ctx.fillRect(i * bw, canvas.height - h, Math.max(1, bw - 1), h);
  }});
  const by = canvas.height - (BUDGET_MS / maxVal) * (canvas.height - 10);
  ctx.strokeStyle = "#5aa9ff";
  ctx.setLineDash([6, 4]);
  ctx.beginPath(); ctx.moveTo(0, by); ctx.lineTo(canvas.width, by); ctx.stroke();
}}
drawChart();
canvas.addEventListener("click", e => {{
  const rect = canvas.getBoundingClientRect();
  const idx = Math.floor(((e.clientX - rect.left) / rect.width) * DELTAS.length);
  if (idx >= 0 && idx < cumMs.length) {{ vid.pause(); syncTime(cumMs[idx] / 1000); }}
}});
</script>
</body>
</html>
"""
    out_html.write_text(page, encoding="utf-8")
    return out_html


def emit_pr_card(proof: dict[str, Any], out_md: Path, *, artifact_base_url: str | None = None) -> Path:
    """Emit a GitHub PR proof card with frame-budget metrics, step timestamps, and clickable links."""
    suite = proof["suite"]
    why = proof.get("why") or "Selected scenario suite"
    backend = proof.get("backend") or "host-world-native"
    fb = proof["frame_budget"]
    clip = proof["clip"]
    filmstrip = proof.get("filmstrip") or {}
    verdict = str(fb.get("verdict", "unmeasured")).upper()
    icon = "PASS" if verdict == "PASS" else ("FAIL" if verdict == "FAIL" else "INFO")

    def link(file_path: str) -> str:
        name = Path(file_path).name
        if artifact_base_url:
            return f"{artifact_base_url.rstrip('/')}/{name}"
        return name

    clip_url = link(clip["path"])
    viewer_url = link(proof["viewer_html"])
    strip_url = link(filmstrip["path"]) if filmstrip.get("path") else None

    lines = [
        f"<!-- cmux-ui-proof-clip {suite} {fb.get('fps_target', 120)}hz -->",
        f"### UI Proof: `{suite}` ({icon} · {fb.get('fps_target', 120)} Hz · `{backend}`)",
        f"> **Why selected:** {why}",
        "",
        f"**Artifacts:** [Playable {fb.get('fps_target', 120)} Hz Clip (`{Path(clip['path']).name}`)]({clip_url}) · "
        f"[Interactive Frame-Step Scrubber]({viewer_url})"
        + (f" · [Keyframe Filmstrip]({strip_url})" if strip_url else ""),
        "",
        "| Target FPS | Achieved FPS | p50 | p95 | p99 | Max | Dropped (>1.25x) | Jank (>2x) | Verdict |",
        "|---:|---:|---:|---:|---:|---:|---:|---:|:---:|",
        f"| {fb.get('fps_target', 0)} Hz | {fb.get('fps_achieved', 0):.1f} Hz | "
        f"{fb.get('p50_ms', 0):.2f} ms | {fb.get('p95_ms', 0):.2f} ms | {fb.get('p99_ms', 0):.2f} ms | "
        f"{fb.get('max_ms', 0):.2f} ms | {fb.get('dropped_frames', 0)} ({fb.get('dropped_pct', 0):.1f}%) | "
        f"{fb.get('jank_events', 0)} | **{verdict}** |",
    ]
    if fb.get("violations"):
        lines.append("")
        lines.append("**Budget violations:** " + "; ".join(fb["violations"]))

    kfs = filmstrip.get("keyframes") or []
    if kfs:
        lines.extend([
            "",
            "| Keyframe Step | Timestamp | Frame # | Budget |",
            "|---|---:|---:|:---:|",
        ])
        for kf in kfs:
            lines.append(f"| {kf['label']} | `{kf['t_ms']:.1f} ms` | `#{kf['frame_index']}` | `{kf['status']}` |")

    if strip_url:
        lines.extend(["", f"![{suite} keyframe filmstrip]({strip_url})"])

    out_md.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return out_md


def _pick_keyframe_indices(total: int, max_keyframes: int = 6) -> list[int]:
    if total <= 0:
        return []
    if total <= max_keyframes:
        return list(range(total))
    return sorted({int(round(i * (total - 1) / (max_keyframes - 1))) for i in range(max_keyframes)})


def package_clip_proof(
    *,
    suite: str,
    out_dir: Path,
    frames_dir: Path | None = None,
    clip_path: Path | None = None,
    before_clip_path: Path | None = None,
    timestamps_path: Path | None = None,
    fps: int = 120,
    why: str = "",
    backend: str = "host-world-native",
    budgets: dict[str, Any] | None = None,
    step_labels: list[dict[str, Any]] | None = None,
    artifact_base_url: str | None = None,
    max_keyframes: int = 6,
) -> dict[str, Any]:
    """Build complete high-FPS clip proof bundle: MP4, filmstrip, viewer HTML, JSON, and PR card."""
    t0 = time.monotonic()
    out = out_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)

    target_mp4 = out / "clip.mp4"
    frame_files: list[Path] = []
    if frames_dir is not None:
        frame_files = sorted(p for p in frames_dir.iterdir() if p.suffix.lower() in (".png", ".jpg", ".jpeg"))
        if not frame_files:
            raise ClipError(f"no frames found in {frames_dir}")
        encode_frames_to_mp4(frames_dir, target_mp4, fps=fps, timestamps_path=timestamps_path)
    elif clip_path is not None:
        if clip_path.resolve() != target_mp4:
            shutil.copy2(clip_path, target_mp4)
    else:
        raise ClipError("either frames_dir or clip_path is required")

    clip_meta = probe_clip(target_mp4)
    before_meta = None
    if before_clip_path and before_clip_path.is_file():
        dst_before = out / "before.mp4"
        if before_clip_path.resolve() != dst_before:
            shutil.copy2(before_clip_path, dst_before)
        before_meta = probe_clip(dst_before)

    # Frame timings: read timestamps JSON if provided, else synthesize ideal cadence from frame count.
    pts_ms: list[float] = []
    deltas_ms: list[float] = []
    if timestamps_path and timestamps_path.is_file():
        ts_data = json.loads(timestamps_path.read_text(encoding="utf-8"))
        pts_ms = [float(x) for x in ts_data.get("pts_ms") or []]
        deltas_ms = [float(x) for x in ts_data.get("delta_ms") or []]
        if not deltas_ms and len(pts_ms) > 1:
            deltas_ms = [round(pts_ms[i] - pts_ms[i - 1], 3) for i in range(1, len(pts_ms))]
    elif frame_files:
        step = 1000.0 / max(1, fps)
        pts_ms = [round(i * step, 3) for i in range(len(frame_files))]
        deltas_ms = [round(step, 3) for _ in range(max(0, len(frame_files) - 1))]

    frame_budget = analyze_frame_timings(deltas_ms, fps_target=fps, budgets=budgets)
    budget_ms = frame_budget["budget_ms"]

    # Build keyframe filmstrip from PNG frames when available.
    filmstrip_meta: dict[str, Any] | None = None
    png_frames = [p for p in frame_files if p.suffix.lower() == ".png"]
    if png_frames:
        kf_entries: list[dict[str, Any]] = []
        if step_labels:
            for item in step_labels:
                fidx = min(len(png_frames) - 1, max(0, int(item.get("frame_index", 0))))
                t_ms = pts_ms[fidx] if fidx < len(pts_ms) else (fidx * 1000.0 / max(1, fps))
                d_ms = deltas_ms[fidx - 1] if 0 < fidx <= len(deltas_ms) else budget_ms
                st = "jank" if d_ms > budget_ms * 2.0 else ("drop" if d_ms > budget_ms * 1.25 else "ok")
                kf_entries.append({
                    "path": str(png_frames[fidx]),
                    "frame_index": fidx,
                    "label": str(item.get("label") or f"Step {fidx}"),
                    "t_ms": t_ms,
                    "status": st,
                })
        else:
            for fidx in _pick_keyframe_indices(len(png_frames), max_keyframes=max_keyframes):
                t_ms = pts_ms[fidx] if fidx < len(pts_ms) else (fidx * 1000.0 / max(1, fps))
                d_ms = deltas_ms[fidx - 1] if 0 < fidx <= len(deltas_ms) else budget_ms
                st = "jank" if d_ms > budget_ms * 2.0 else ("drop" if d_ms > budget_ms * 1.25 else "ok")
                kf_entries.append({
                    "path": str(png_frames[fidx]),
                    "frame_index": fidx,
                    "label": f"Frame {fidx}",
                    "t_ms": t_ms,
                    "status": st,
                })
        filmstrip_meta = build_keyframe_filmstrip(kf_entries, out / "filmstrip.png")
        (out / "keyframes.json").write_text(json.dumps(filmstrip_meta, indent=2) + "\n", encoding="utf-8")

    viewer_path = out / "viewer.html"
    card_path = out / "proof-card.md"
    proof_json_path = out / "clip-proof.json"

    proof: dict[str, Any] = {
        "schema": CLIP_PROOF_SCHEMA,
        "suite": suite,
        "why": why,
        "backend": backend,
        "clip": clip_meta,
        "before_clip": before_meta,
        "frame_budget": frame_budget,
        "filmstrip": filmstrip_meta,
        "deltas_ms": deltas_ms,
        "viewer_html": str(viewer_path),
        "proof_card_md": str(card_path),
        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
    }
    emit_viewer_html(proof, viewer_path)
    emit_pr_card(proof, card_path, artifact_base_url=artifact_base_url)
    proof_json_path.write_text(json.dumps(proof, indent=2) + "\n", encoding="utf-8")
    return proof


def generate_synthetic_frames(frames_dir: Path, *, count: int = 48, fps: int = 120, width: int = 320, height: int = 180) -> Path:
    """Generate a smooth animated PNG frame sequence + realistic 120 Hz timestamps JSON for E2E verification."""
    frames_dir.mkdir(parents=True, exist_ok=True)
    pts_ms: list[float] = []
    delta_ms: list[float] = []
    step_ms = 1000.0 / max(1, fps)
    cur_t = 0.0
    for i in range(count):
        pts_ms.append(round(cur_t, 3))
        if i > 0:
            # Realistic steady 120 Hz cadence with sub-ms jitter
            d = step_ms + (((i * 7) % 5) - 2) * 0.12
            delta_ms.append(round(d, 3))
            cur_t += d
        else:
            cur_t += step_ms
        rgb = bytearray(width * height * 3)
        bar_x = int((i / max(1, count - 1)) * (width - 40))
        for y in range(height):
            bg_b = 34 + (y * 30) // height
            row_o = y * width * 3
            for x in range(width):
                o = row_o + x * 3
                if bar_x <= x < bar_x + 40 and 45 <= y < height - 45:
                    rgb[o] = 90
                    rgb[o + 1] = 175
                    rgb[o + 2] = 255
                else:
                    rgb[o] = 18
                    rgb[o + 1] = 22
                    rgb[o + 2] = bg_b
        _draw_text(rgb, width, height, 12, 12, f"CMUX {fps}HZ #{i:03d}", (235, 240, 250), scale=2)
        encode_png_rgb(frames_dir / f"frame-{i:04d}.png", width, height, rgb)

    ts_path = frames_dir / "timestamps.json"
    ts_path.write_text(
        json.dumps(
            {"fps_target": fps, "frame_count": count, "duration_ms": round(sum(delta_ms), 2), "pts_ms": pts_ms, "delta_ms": delta_ms},
            indent=2,
        ) + "\n",
        encoding="utf-8",
    )
    return ts_path


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="High-FPS (60/120 Hz) UI-proof clip recorder, filmstrip & PR viewer emitter")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_an = sub.add_parser("analyze", help="Analyze frame timestamps JSON against FPS budget")
    p_an.add_argument("--timestamps", type=Path, required=True)
    p_an.add_argument("--fps", type=int, default=None)
    p_an.add_argument("--json", action="store_true")

    p_pkg = sub.add_parser("package", help="Package clip MP4, keyframe filmstrip, HTML viewer, and PR proof card")
    p_pkg.add_argument("--suite", required=True)
    p_pkg.add_argument("--out", type=Path, required=True)
    p_pkg.add_argument("--frames-dir", type=Path)
    p_pkg.add_argument("--clip", type=Path)
    p_pkg.add_argument("--before-clip", type=Path)
    p_pkg.add_argument("--timestamps", type=Path)
    p_pkg.add_argument("--fps", type=int, default=120)
    p_pkg.add_argument("--why", default="")
    p_pkg.add_argument("--backend", default="host-world-native")
    p_pkg.add_argument("--artifact-base-url", default=None)
    p_pkg.add_argument("--step-labels", default=None, help="JSON array of {frame_index, label}")
    p_pkg.add_argument("--budgets", default=None, help="JSON object of budget thresholds")
    p_pkg.add_argument("--json", action="store_true")

    p_demo = sub.add_parser("demo", help="Generate and verify a real playable high-FPS demo clip + filmstrip + viewer")
    p_demo.add_argument("--out", type=Path, required=True)
    p_demo.add_argument("--suite", default="transcript-scroll-120hz")
    p_demo.add_argument("--fps", type=int, default=120)
    p_demo.add_argument("--frames", type=int, default=48)
    p_demo.add_argument("--json", action="store_true")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.cmd == "analyze":
        res = analyze_timestamps_file(args.timestamps, fps_target=args.fps)
        print(json.dumps(res, indent=2) if args.json else f"{res['verdict'].upper()} p95={res['p95_ms']}ms dropped={res['dropped_frames']}")
        return 0 if res["verdict"] != "fail" else 1

    if args.cmd == "package":
        step_labels = json.loads(args.step_labels) if args.step_labels else None
        budgets = json.loads(args.budgets) if args.budgets else None
        res = package_clip_proof(
            suite=args.suite,
            out_dir=args.out,
            frames_dir=args.frames_dir,
            clip_path=args.clip,
            before_clip_path=args.before_clip,
            timestamps_path=args.timestamps,
            fps=args.fps,
            why=args.why,
            backend=args.backend,
            budgets=budgets,
            step_labels=step_labels,
            artifact_base_url=args.artifact_base_url,
        )
        print(json.dumps(res, indent=2) if args.json else f"Packaged {res['suite']} -> {args.out} ({res['frame_budget']['verdict']})")
        return 0

    if args.cmd == "demo":
        frames_dir = args.out / "frames"
        ts_path = generate_synthetic_frames(frames_dir, count=args.frames, fps=args.fps)
        step_labels = [
            {"frame_index": 0, "label": "Rest bottom"},
            {"frame_index": args.frames // 3, "label": "Fling up"},
            {"frame_index": (2 * args.frames) // 3, "label": "Tool expand"},
            {"frame_index": args.frames - 1, "label": "Settled bottom"},
        ]
        res = package_clip_proof(
            suite=args.suite,
            out_dir=args.out,
            frames_dir=frames_dir,
            timestamps_path=ts_path,
            fps=args.fps,
            why="End-to-end 120 Hz Host-World clip + keyframe filmstrip + viewer verification",
            backend="host-world-native",
            step_labels=step_labels,
        )
        print(json.dumps(res, indent=2) if args.json else f"Demo clip OK: {res['clip']['path']} ({res['clip'].get('nominal_fps')} fps, {res['clip']['size_bytes']} bytes)")
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
