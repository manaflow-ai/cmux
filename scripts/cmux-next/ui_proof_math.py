#!/usr/bin/env python3
"""Direct render + deterministic mathematical proof runner for cmux-next.

Proves visual, geometry, CSS, and rendering invariants directly in seconds via:
  1. Warm Chromium / visual-proof-daemon reports (`from-warm-web`)
  2. Fast headless Swift / AppKit tests emitting `CMUX_MATH_PROOF:` lines (`from-swift-test`)
  3. Generic metric + assertion specs (`evaluate`)

Emits a structured `cmux-proof-record` JSON payload and Markdown PR comment matching the
`math-proof` schema (and compatible with `scripts/ci/proof_record.py`'s marker, fence,
and 32 KiB comment budget).

Stdlib only.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
import re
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
REPO_ROOT = HERE.parents[1]
DEFAULT_SWIFT_PACKAGE = REPO_ROOT / "Packages" / "macOS" / "CmuxNext"

KIND = "cmux-proof-record"
VERSION = 1
SCHEMA = 1
MATH_PROOF_SCHEMA_VERSION = 1
DEFAULT_SUITE = "math-proof"
DEFAULT_TOOL = "scripts/cmux-next/ui_proof_math.py"
COMMENT_BUDGET = 32000

ALLOWED_OPS = frozenset({"==", "!=", "<=", "<", ">=", ">", "approx"})
NUMERIC_OPS = frozenset({"<=", "<", ">=", ">", "approx"})
DEFAULT_APPROX_TOL = 1e-6

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
MARKER_RE = re.compile(r"<!-- cmux-proof-record (?P<suite>[a-z-]+) (?P<sha>[0-9a-f]{40}) -->")
FENCE_RE = re.compile(r"```json\n(?P<body>\{.*?\})\n```", re.S)

SWIFT_ASSERTION_PREFIX = "CMUX_MATH_PROOF:"
SWIFT_RENDER_PREFIX = "CMUX_MATH_PROOF_RENDER:"

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
NON_FINITE_STRINGS = frozenset({"nan", "+nan", "-nan", "inf", "+inf", "-inf", "infinity", "+infinity", "-infinity"})

_MISSING = object()


# ---------------------------------------------------------------------------
# Strict mathematical assertion evaluation
# ---------------------------------------------------------------------------


def _is_non_finite_value(value: Any) -> bool:
    if isinstance(value, bool):
        return False
    if isinstance(value, (int, float)):
        return not math.isfinite(float(value))
    if isinstance(value, str) and value.strip().lower() in NON_FINITE_STRINGS:
        return True
    return False


def _as_finite_float(value: Any) -> float | None:
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        f = float(value)
        return f if math.isfinite(f) else None
    return None


def _clean_json_value(value: Any) -> Any:
    """Convert non-finite floats to explicit string tokens so JSON output is strictly RFC 8259 valid."""
    if isinstance(value, bool) or value is None:
        return value
    if isinstance(value, float):
        if math.isnan(value):
            return "NaN"
        if math.isinf(value):
            return "Infinity" if value > 0 else "-Infinity"
        return value
    return value


def evaluate_assertion(spec: dict[str, Any], metrics: dict[str, Any] | None = None) -> dict[str, Any]:
    """Deterministically evaluate one mathematical assertion spec against optional METRICS.

    Always fails closed on missing values, NaN/Inf, type mismatches, or unknown operators.
    """
    if not isinstance(spec, dict):
        return {
            "name": "<invalid>",
            "op": "==",
            "actual": None,
            "expected": None,
            "unit": "",
            "passed": False,
            "reason": "assertion spec must be an object",
        }

    name = str(spec.get("name") or spec.get("metric") or "").strip()
    op = str(spec.get("op") or "").strip()
    unit = str(spec.get("unit") or "")
    source = str(spec.get("source") or "").strip()
    metric_key = str(spec.get("metric") or name)

    if "actual" in spec:
        actual = spec["actual"]
    elif isinstance(metrics, dict) and metric_key in metrics:
        actual = metrics[metric_key]
    else:
        actual = _MISSING

    has_expected = "expected" in spec
    expected = spec.get("expected")
    tol_raw = spec.get("tol", DEFAULT_APPROX_TOL)

    def _result(passed: bool, reason: str | None = None) -> dict[str, Any]:
        out: dict[str, Any] = {
            "name": name or "<unnamed>",
            "op": op,
            "actual": None if actual is _MISSING else _clean_json_value(actual),
            "expected": _clean_json_value(expected),
            "unit": unit,
            "passed": bool(passed),
        }
        if op == "approx":
            out["tol"] = _clean_json_value(tol_raw)
        if source:
            out["source"] = source
        if reason:
            out["reason"] = reason
        return out

    if not name:
        return _result(False, "missing assertion name")
    if op not in ALLOWED_OPS:
        return _result(False, f"unsupported operator {op!r}")
    if actual is _MISSING or actual is None:
        return _result(False, f"missing metric value for {metric_key!r}")
    if not has_expected or expected is None:
        return _result(False, "missing expected bound")

    if op in NUMERIC_OPS:
        if _is_non_finite_value(actual):
            return _result(False, f"actual value is non-finite ({actual!r})")
        if _is_non_finite_value(expected):
            return _result(False, f"expected value is non-finite ({expected!r})")
        a_num = _as_finite_float(actual)
        e_num = _as_finite_float(expected)
        if a_num is None:
            return _result(False, f"actual value {actual!r} is not a finite number")
        if e_num is None:
            return _result(False, f"expected value {expected!r} is not a finite number")

        if op == "<=":
            ok = a_num <= e_num
        elif op == "<":
            ok = a_num < e_num
        elif op == ">=":
            ok = a_num >= e_num
        elif op == ">":
            ok = a_num > e_num
        else:  # approx
            if _is_non_finite_value(tol_raw):
                return _result(False, f"tolerance is non-finite ({tol_raw!r})")
            tol_num = _as_finite_float(tol_raw)
            if tol_num is None or tol_num < 0:
                return _result(False, f"tolerance must be a finite number >= 0 (got {tol_raw!r})")
            diff = abs(a_num - e_num)
            ok = math.isfinite(diff) and diff <= tol_num
            if not ok:
                return _result(False, f"|{a_num} - {e_num}| = {diff:g} > tol {tol_num:g}")
        return _result(ok, None if ok else f"{a_num:g} {op} {e_num:g} failed")

    # Equality / inequality: "==" or "!="
    if isinstance(actual, bool) or isinstance(expected, bool):
        if not (isinstance(actual, bool) and isinstance(expected, bool)):
            return _result(
                False,
                f"type mismatch: actual is {type(actual).__name__}, expected is {type(expected).__name__}",
            )
        ok = (actual is expected) if op == "==" else (actual is not expected)
        return _result(ok, None if ok else f"{actual!r} {op} {expected!r} failed")

    if isinstance(actual, (int, float)) or isinstance(expected, (int, float)):
        if _is_non_finite_value(actual) or _is_non_finite_value(expected):
            return _result(False, f"non-finite numeric comparison ({actual!r} {op} {expected!r})")
        a_num = _as_finite_float(actual)
        e_num = _as_finite_float(expected)
        if a_num is None or e_num is None:
            return _result(
                False,
                f"type mismatch: actual is {type(actual).__name__}, expected is {type(expected).__name__}",
            )
        ok = (a_num == e_num) if op == "==" else (a_num != e_num)
        return _result(ok, None if ok else f"{a_num:g} {op} {e_num:g} failed")

    if isinstance(actual, str) and isinstance(expected, str):
        ok = (actual == expected) if op == "==" else (actual != expected)
        return _result(ok, None if ok else f"{actual!r} {op} {expected!r} failed")

    return _result(
        False,
        f"unsupported value types for {op!r}: {type(actual).__name__} vs {type(expected).__name__}",
    )


def evaluate_assertions(
    specs: list[dict[str, Any]],
    metrics: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Evaluate a list of assertion specs and return a summary dict."""
    results = [evaluate_assertion(spec, metrics) for spec in specs]
    checked = len(results)
    failed = sum(1 for r in results if not r["passed"])
    passed = checked > 0 and failed == 0
    return {
        "passed": passed,
        "checked": checked,
        "failed": failed,
        "assertions": results,
    }


# ---------------------------------------------------------------------------
# PNG inspection & optional contact sheet
# ---------------------------------------------------------------------------


def read_png_dimensions(path: Path) -> tuple[int, int] | None:
    """Read (width, height) from a PNG IHDR header using stdlib only."""
    try:
        with path.open("rb") as fh:
            header = fh.read(24)
    except OSError:
        return None
    if len(header) < 24 or header[:8] != PNG_SIGNATURE or header[12:16] != b"IHDR":
        return None
    width, height = struct.unpack(">II", header[16:24])
    if width <= 0 or height <= 0:
        return None
    return int(width), int(height)


def sha256_file(path: Path) -> str | None:
    try:
        h = hashlib.sha256()
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(65536), b""):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return None


def normalize_renders(
    raw_renders: list[dict[str, Any]] | None,
    *,
    base_dir: Path | None = None,
    relative_to: Path | None = None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Normalize render metadata entries and derive proof_record-compatible captures."""
    renders: list[dict[str, Any]] = []
    captures: list[dict[str, Any]] = []
    seen_keys: set[tuple[str, str]] = set()

    for idx, item in enumerate(raw_renders or []):
        if not isinstance(item, dict):
            continue
        raw_path = str(item.get("path") or item.get("outPath") or "").strip()
        if not raw_path:
            continue
        path_obj = Path(raw_path)
        resolved = path_obj if path_obj.is_absolute() or base_dir is None else (base_dir / path_obj)
        name = str(item.get("name") or path_obj.stem or f"render-{idx + 1}").strip()

        width = int(item.get("width") or 0)
        height = int(item.get("height") or 0)
        if (width <= 0 or height <= 0) and resolved.is_file():
            dims = read_png_dimensions(resolved)
            if dims is not None:
                width, height = dims

        display_path = raw_path
        if relative_to is not None:
            try:
                display_path = resolved.resolve().relative_to(relative_to.resolve()).as_posix()
            except ValueError:
                display_path = path_obj.name if path_obj.is_absolute() else raw_path
        elif path_obj.is_absolute():
            display_path = path_obj.name

        dedupe_key = (name, display_path)
        if dedupe_key in seen_keys:
            continue
        seen_keys.add(dedupe_key)

        entry: dict[str, Any] = {
            "name": name,
            "path": display_path,
            "width": width,
            "height": height,
        }
        renders.append(entry)

        digest = str(item.get("sha256") or "")
        if not digest and resolved.is_file():
            digest = sha256_file(resolved) or ""
        diff_ratio = item.get("diff_ratio")
        verdict = str(item.get("capture_verdict") or "")
        if verdict not in ("same", "changed", "new", "missing", "unbaselined"):
            if isinstance(diff_ratio, (int, float)) and math.isfinite(float(diff_ratio)):
                verdict = "same" if float(diff_ratio) == 0.0 else "changed"
            else:
                verdict = "unbaselined"
        cap: dict[str, Any] = {
            "name": name,
            "verdict": verdict,
            "diff_ratio": round(float(diff_ratio), 6) if isinstance(diff_ratio, (int, float)) else None,
        }
        if digest:
            cap["sha256"] = digest
        captures.append(cap)

    return renders, captures


def _paeth_predictor(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def _decode_png_rgba(path: Path) -> tuple[int, int, bytearray] | None:
    """Stdlib decoder for non-interlaced 8-bit RGB/RGBA/Grayscale PNGs -> (width, height, rgba_bytes)."""
    try:
        data = path.read_bytes()
    except OSError:
        return None
    if len(data) < 33 or data[:8] != PNG_SIGNATURE:
        return None
    pos = 8
    width = height = bit_depth = color_type = interlace = 0
    idat = bytearray()
    while pos + 12 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        body_start = pos + 8
        body_end = body_start + length
        if body_end + 4 > len(data):
            return None
        body = data[body_start:body_end]
        pos = body_end + 4
        if ctype == b"IHDR" and length == 13:
            width, height, bit_depth, color_type, _comp, _filt, interlace = struct.unpack(">IIBBBBB", body)
        elif ctype == b"IDAT":
            idat.extend(body)
        elif ctype == b"IEND":
            break
    if width <= 0 or height <= 0 or bit_depth != 8 or interlace != 0:
        return None
    bpp_map = {0: 1, 2: 3, 4: 2, 6: 4}
    bpp = bpp_map.get(color_type)
    if bpp is None:
        return None
    try:
        raw = zlib.decompress(bytes(idat))
    except zlib.error:
        return None
    stride = width * bpp
    if len(raw) < height * (1 + stride):
        return None

    rgba = bytearray(width * height * 4)
    prev = bytearray(stride)
    in_pos = 0
    for y in range(height):
        filt = raw[in_pos]
        in_pos += 1
        row = bytearray(raw[in_pos : in_pos + stride])
        in_pos += stride
        if filt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif filt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif filt == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif filt == 4:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                up = prev[i]
                up_left = prev[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + _paeth_predictor(left, up, up_left)) & 0xFF
        elif filt != 0:
            return None
        prev = row

        out_row = y * width * 4
        if color_type == 6:
            rgba[out_row : out_row + width * 4] = row
        elif color_type == 2:
            for x in range(width):
                si = x * 3
                di = out_row + x * 4
                rgba[di] = row[si]
                rgba[di + 1] = row[si + 1]
                rgba[di + 2] = row[si + 2]
                rgba[di + 3] = 255
        elif color_type == 0:
            for x in range(width):
                g = row[x]
                di = out_row + x * 4
                rgba[di] = g
                rgba[di + 1] = g
                rgba[di + 2] = g
                rgba[di + 3] = 255
        elif color_type == 4:
            for x in range(width):
                g = row[x * 2]
                di = out_row + x * 4
                rgba[di] = g
                rgba[di + 1] = g
                rgba[di + 2] = g
                rgba[di + 3] = row[x * 2 + 1]
    return width, height, rgba


def _encode_png_rgba(width: int, height: int, rgba: bytes | bytearray) -> bytes:
    """Stdlib encoder for 8-bit RGBA PNG."""
    stride = width * 4
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        rows.extend(rgba[y * stride : (y + 1) * stride])

    def _chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return PNG_SIGNATURE + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + _chunk(b"IEND", b"")


def build_contact_sheet(render_paths: list[Path], out_path: Path, *, gap: int = 12) -> dict[str, Any] | None:
    """Stitch existing PNG renders into a horizontal contact sheet (pure stdlib, with PIL/ffmpeg fallback)."""
    existing = [p for p in render_paths if p.is_file() and read_png_dimensions(p) is not None]
    if not existing:
        return None
    out_path.parent.mkdir(parents=True, exist_ok=True)

    # Pure-stdlib RGBA stitcher (zero third-party dependencies).
    decoded = [_decode_png_rgba(p) for p in existing]
    if all(d is not None for d in decoded):
        imgs = [d for d in decoded if d is not None]
        total_w = sum(w for w, _, _ in imgs) + gap * max(0, len(imgs) - 1)
        max_h = max(h for _, h, _ in imgs)
        bg = bytes((24, 24, 28, 255))
        canvas = bytearray(bg * (total_w * max_h))
        x_off = 0
        for w, h, buf in imgs:
            for y in range(h):
                src_s = y * w * 4
                dst_s = (y * total_w + x_off) * 4
                canvas[dst_s : dst_s + w * 4] = buf[src_s : src_s + w * 4]
            x_off += w + gap
        out_path.write_bytes(_encode_png_rgba(total_w, max_h, canvas))
        return {"name": "contact-sheet", "path": str(out_path), "width": total_w, "height": max_h}

    # Fallback: Pillow when installed (handles indexed/16-bit/interlaced PNGs).
    try:
        from PIL import Image  # type: ignore[import-not-found]

        imgs_pil = [Image.open(p).convert("RGBA") for p in existing]
        total_w = sum(im.width for im in imgs_pil) + gap * max(0, len(imgs_pil) - 1)
        max_h = max(im.height for im in imgs_pil)
        canvas_pil = Image.new("RGBA", (total_w, max_h), (24, 24, 28, 255))
        x = 0
        for im in imgs_pil:
            canvas_pil.paste(im, (x, 0))
            x += im.width + gap
            im.close()
        canvas_pil.save(out_path, format="PNG")
        canvas_pil.close()
        dims = read_png_dimensions(out_path)
        if dims is not None:
            return {"name": "contact-sheet", "path": str(out_path), "width": dims[0], "height": dims[1]}
    except Exception:
        pass

    # Final fallback: ffmpeg hstack when available.
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg and len(existing) >= 2:
        cmd = [ffmpeg, "-y", "-loglevel", "error"]
        for p in existing:
            cmd += ["-i", str(p)]
        cmd += ["-filter_complex", f"hstack=inputs={len(existing)}", str(out_path)]
        done = subprocess.run(cmd, capture_output=True, text=True, check=False, timeout=30)
        if done.returncode == 0:
            dims = read_png_dimensions(out_path)
            if dims is not None:
                return {"name": "contact-sheet", "path": str(out_path), "width": dims[0], "height": dims[1]}
    elif len(existing) == 1:
        shutil.copy2(existing[0], out_path)
        dims = read_png_dimensions(out_path)
        if dims is not None:
            return {"name": "contact-sheet", "path": str(out_path), "width": dims[0], "height": dims[1]}
    return None


# ---------------------------------------------------------------------------
# Proof record construction & Markdown rendering
# ---------------------------------------------------------------------------


def _iso_utc(epoch_s: float) -> str:
    return dt.datetime.fromtimestamp(epoch_s, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def build_math_proof_record(
    *,
    repo: str,
    pr: int,
    head: str,
    runner: str,
    evaluation: dict[str, Any],
    renders: list[dict[str, Any]] | None = None,
    captures: list[dict[str, Any]] | None = None,
    suite: str = DEFAULT_SUITE,
    base_sha: str = "",
    flows: list[str] | None = None,
    runs: list[dict[str, Any]] | None = None,
    changed: int = 0,
    diffed: bool = False,
    invariants_passed: bool | None = None,
    pushed_at: float | None = None,
    push_to_proof_s: float | None = None,
    duration_s: float | None = None,
    now: float | None = None,
    tool: str = DEFAULT_TOOL,
) -> dict[str, Any]:
    """Assemble a verified `math-proof` `cmux-proof-record` dict."""
    head_clean = str(head or "").strip().lower()
    if not SHA40_RE.fullmatch(head_clean):
        raise ValueError(f"head must be a 40-char lowercase hex commit SHA (got {head!r})")
    if not repo or "/" not in repo:
        raise ValueError(f"repo must be OWNER/NAME (got {repo!r})")

    assertions = list(evaluation.get("assertions") or [])
    checked = int(evaluation.get("checked", len(assertions)))
    failed = int(evaluation.get("failed", sum(1 for a in assertions if not a.get("passed"))))
    math_passed = bool(evaluation.get("passed")) and checked > 0 and failed == 0

    render_list = list(renders or [])
    capture_list = list(captures or [])

    if runs is None:
        run_note = ""
        if checked == 0:
            run_note = "no math assertions were evaluated"
        elif failed > 0:
            bad_names = [str(a.get("name") or "?") for a in assertions if not a.get("passed")][:5]
            run_note = f"{failed}/{checked} assertions failed: {', '.join(bad_names)}"
        run_entry: dict[str, Any] = {
            "name": runner,
            "result": "pass" if math_passed else "fail",
        }
        if duration_s is not None:
            run_entry["seconds"] = round(float(duration_s), 2)
        if run_note:
            run_entry["note"] = run_note[:300]
        run_list = [run_entry]
    else:
        run_list = list(runs)

    runs_ok = bool(run_list) and all(isinstance(r, dict) and r.get("result") == "pass" for r in run_list)
    overall_passed = math_passed and runs_ok
    verdict = "pass" if overall_passed else "fail"

    now_ts = time.time() if now is None else float(now)
    timing: dict[str, Any] = {"proof_at": _iso_utc(now_ts)}
    if pushed_at is not None:
        timing["pushed_at"] = _iso_utc(float(pushed_at))
        if push_to_proof_s is None:
            push_to_proof_s = max(0.0, now_ts - float(pushed_at))
    if push_to_proof_s is not None:
        timing["push_to_proof_s"] = round(float(push_to_proof_s), 1)
    elif duration_s is not None:
        timing["push_to_proof_s"] = round(float(duration_s), 1)
    if duration_s is not None:
        timing["verify_s"] = round(float(duration_s), 2)

    inv_ok = overall_passed if invariants_passed is None else bool(invariants_passed and overall_passed)
    selection_flows = list(flows) if flows is not None else [str(a.get("name") or "") for a in assertions if a.get("name")]

    record: dict[str, Any] = {
        "schema": SCHEMA,
        "kind": KIND,
        "version": VERSION,
        "suite": suite,
        "repo": repo,
        "pr": int(pr),
        "head": head_clean,
        "head_sha": head_clean,
        "selection": {"flows": selection_flows},
        "runs": run_list,
        "captures": capture_list,
        "verdict": verdict,
        "timing": timing,
        "tool": tool,
        "visual": {
            "screens": len(render_list),
            "changed": int(changed),
            "diffed": bool(diffed),
            "video": False,
            "invariants_passed": inv_ok,
        },
        "math_proof": {
            "schema_version": MATH_PROOF_SCHEMA_VERSION,
            "runner": runner,
            "passed": overall_passed,
            "checked": checked,
            "failed": failed,
            "assertions": assertions,
            "renders": render_list,
        },
    }
    if base_sha:
        record["base_sha"] = base_sha
    return record


def _fmt_value(value: Any, unit: str = "") -> str:
    if value is None:
        return "missing"
    if isinstance(value, bool):
        txt = "true" if value else "false"
    elif isinstance(value, float):
        txt = f"{value:g}" if math.isfinite(value) else str(value)
    else:
        txt = str(value)
    return f"{txt} {unit}".strip() if unit else txt


def _fmt_bound(assertion: dict[str, Any]) -> str:
    op = str(assertion.get("op") or "")
    unit = str(assertion.get("unit") or "")
    exp_txt = _fmt_value(assertion.get("expected"), unit)
    if op == "approx":
        tol = assertion.get("tol", DEFAULT_APPROX_TOL)
        tol_txt = _fmt_value(tol, unit)
        return f"approx {exp_txt} (+/- {tol_txt})"
    return f"{op} {exp_txt}".strip()


def _md_escape(text: str) -> str:
    return str(text).replace("|", "\\|").replace("\n", " ").strip()


def render_assertion_table(
    math_proof: dict[str, Any] | None,
    *,
    header: str = "| Assertion | Actual | Bound | Status |",
) -> str:
    """Render a clean Markdown assertion table from a `math_proof` payload."""
    mp = math_proof if isinstance(math_proof, dict) else {}
    assertions = mp.get("assertions") if isinstance(mp.get("assertions"), list) else []
    lines = [
        header,
        "|---|---|---|---|",
    ]
    if assertions:
        for a in assertions:
            if not isinstance(a, dict):
                continue
            unit = str(a.get("unit") or "")
            name = _md_escape(str(a.get("name") or "?"))
            actual_txt = _md_escape(_fmt_value(a.get("actual"), unit))
            bound_txt = _md_escape(_fmt_bound(a))
            if a.get("passed"):
                status_txt = "PASS"
            else:
                reason = _md_escape(str(a.get("reason") or ""))
                status_txt = f"FAIL ({reason})" if reason else "FAIL"
            lines.append(f"| `{name}` | `{actual_txt}` | `{bound_txt}` | {status_txt} |")
    else:
        lines.append("| _(none)_ | - | - | FAIL (no assertions evaluated) |")
    return "\n".join(lines)


def render_markdown(record: dict[str, Any], *, render_base_url: str = "") -> str:
    """Format a concise PR comment with the exact `proof_record.py` marker, assertion table,
    render links, and embedded JSON fence within COMMENT_BUDGET."""
    suite = str(record.get("suite") or DEFAULT_SUITE)
    head_sha = str(record.get("head_sha") or record.get("head") or "")
    if not SHA40_RE.fullmatch(head_sha):
        raise ValueError(f"record head_sha must be a 40-char hex SHA (got {head_sha!r})")
    if not re.fullmatch(r"[a-z-]+", suite):
        raise ValueError(f"record suite must match [a-z-]+ (got {suite!r})")

    verdict = str(record.get("verdict") or "fail")
    mp = record.get("math_proof") if isinstance(record.get("math_proof"), dict) else {}
    runner = str(mp.get("runner") or "math-proof")
    checked = int(mp.get("checked") or 0)
    failed = int(mp.get("failed") or 0)
    passed_count = max(0, checked - failed)
    assertions = mp.get("assertions") if isinstance(mp.get("assertions"), list) else []
    renders = mp.get("renders") if isinstance(mp.get("renders"), list) else []
    timing = record.get("timing") if isinstance(record.get("timing"), dict) else {}
    sec = timing.get("verify_s") if timing.get("verify_s") is not None else timing.get("push_to_proof_s")

    badge = "PASS" if verdict == "pass" else "FAIL"
    timing_txt = f", {sec}s" if sec is not None else ""
    lines = [
        f"**Math proof** (`{suite}`) at `{head_sha[:12]}` via `{runner}`: **{badge}** "
        f"({passed_count}/{checked} assertions passed{timing_txt})",
        "",
        render_assertion_table(mp),
    ]

    if renders:
        base = render_base_url.rstrip("/")
        lines += [
            "",
            "| Render | Dimensions | Artifact |",
            "|---|---|---|",
        ]
        for r in renders:
            if not isinstance(r, dict):
                continue
            rname = _md_escape(str(r.get("name") or "render"))
            rpath = str(r.get("path") or "")
            w = int(r.get("width") or 0)
            h = int(r.get("height") or 0)
            dims = f"{w}x{h}" if w > 0 and h > 0 else "-"
            if base and rpath and not rpath.startswith(("http://", "https://")):
                href = f"{base}/{rpath.lstrip('/')}"
                link = f"[{_md_escape(Path(rpath).name)}]({href})"
            elif rpath.startswith(("http://", "https://")):
                link = f"[{_md_escape(rname)}]({rpath})"
            else:
                link = f"`{_md_escape(rpath)}`"
            lines.append(f"| `{rname}` | {dims} | {link} |")

    marker = f"<!-- {KIND} {suite} {head_sha} -->"
    summary_md = "\n".join(lines)

    def _wrap(body_json: str, summary: str) -> str:
        return (
            f"{marker}\n{summary}\n\n"
            f"<details><summary>Proof record</summary>\n\n```json\n{body_json}\n```\n</details>\n"
        )

    short_caps = [
        {**c, "sha256": c["sha256"][:12]} if isinstance(c, dict) and isinstance(c.get("sha256"), str) else c
        for c in (record.get("captures") or [])
    ]
    short_rec = {**record, "captures": short_caps}
    forms = (
        json.dumps(record, indent=1, sort_keys=True),
        json.dumps(record, separators=(",", ":"), sort_keys=True),
        json.dumps(short_rec, separators=(",", ":"), sort_keys=True),
    )
    for form in forms:
        rendered = _wrap(form, summary_md)
        if len(rendered) <= COMMENT_BUDGET:
            return rendered

    # Fallback: truncate the human table if huge while keeping the full machine-readable JSON.
    compact_summary = (
        f"**Math proof** (`{suite}`) at `{head_sha[:12]}` via `{runner}`: **{badge}** "
        f"({passed_count}/{checked} assertions passed{timing_txt})"
    )
    rendered = _wrap(forms[-1], compact_summary)
    if len(rendered) > COMMENT_BUDGET:
        raise ValueError(f"proof record comment is {len(rendered)} characters, past {COMMENT_BUDGET}")
    return rendered


def parse_markdown_record(comment_body: str) -> dict[str, Any] | None:
    """Parse a `cmux-proof-record` back out of a rendered Markdown PR comment."""
    m = MARKER_RE.search(comment_body or "")
    f = FENCE_RE.search(comment_body or "")
    if not (m and f):
        return None
    try:
        record = json.loads(f.group("body"))
    except ValueError:
        return None
    if not isinstance(record, dict):
        return None
    rec_sha = record.get("head_sha") or record.get("head")
    if record.get("suite") != m.group("suite") or rec_sha != m.group("sha"):
        return None
    return record


# ---------------------------------------------------------------------------
# Warm-web daemon report -> math-proof converter
# ---------------------------------------------------------------------------


def _extract_warm_web_shots(report: Any) -> tuple[list[dict[str, Any]], dict[str, Any], list[dict[str, Any]]]:
    """Normalize any visual-proof-daemon / ui_proof_exec / ui_proof_warm_web report shape into:
    (shots, frame_budgets, top_level_violations).
    """
    if isinstance(report, list):
        shots = [s for s in report if isinstance(s, dict)]
        return shots, {}, []
    if not isinstance(report, dict):
        raise ValueError("warm-web report must be a JSON object or array of shot objects")

    # Single VisualProofShotResponse from `visual-proof-daemon.ts shot --json`
    if "screenshot" in report or ("geometry" in report and "violations" in report and "shots" not in report):
        return [report], {}, []

    shots: list[dict[str, Any]] = []
    frame_budgets: dict[str, Any] = {}
    top_violations: list[dict[str, Any]] = []

    if isinstance(report.get("frame_budgets"), dict):
        frame_budgets = dict(report["frame_budgets"])
    if isinstance(report.get("violations"), list):
        top_violations.extend(v for v in report["violations"] if isinstance(v, dict))

    if isinstance(report.get("shots"), list):
        shots.extend(s for s in report["shots"] if isinstance(s, dict))
    elif isinstance(report.get("suites"), list):
        for suite in report["suites"]:
            if not isinstance(suite, dict):
                continue
            if isinstance(suite.get("shots"), list):
                shots.extend(s for s in suite["shots"] if isinstance(s, dict))
            if isinstance(suite.get("violations"), list):
                top_violations.extend(v for v in suite["violations"] if isinstance(v, dict))
            if not frame_budgets and isinstance(suite.get("frame_budgets"), dict):
                frame_budgets = dict(suite["frame_budgets"])

    return shots, frame_budgets, top_violations


def from_warm_web_report(
    report: Any,
    *,
    repo: str,
    pr: int,
    head: str,
    suite: str = DEFAULT_SUITE,
    base_sha: str = "",
    runner: str = "warm-web-daemon",
    max_cls: float = 0.01,
    max_overflow_px: float = 0.0,
    max_fsl: int = 0,
    max_pixel_diff_pct: float | None = None,
    max_p95_frame_ms: float | None = None,
    extra_assertions: list[dict[str, Any]] | None = None,
    report_dir: Path | None = None,
    contact_sheet_path: Path | None = None,
    pushed_at: float | None = None,
    push_to_proof_s: float | None = None,
    now: float | None = None,
) -> dict[str, Any]:
    """Convert a visual-proof-daemon or warm-web suite report into a `math-proof` `cmux-proof-record`."""
    shots, frame_budgets, top_violations = _extract_warm_web_shots(report)

    all_violations: list[dict[str, Any]] = []
    seen_viol: set[tuple[str, str, str]] = set()

    def _add_violation(v: dict[str, Any]) -> None:
        key = (str(v.get("kind") or ""), str(v.get("selector") or ""), str(v.get("message") or ""))
        if key not in seen_viol:
            seen_viol.add(key)
            all_violations.append(v)

    for v in top_violations:
        _add_violation(v)

    max_cls_measured: float | None = None
    max_overflow_measured = 0.0
    total_fsl = 0
    saw_fsl = False
    worst_p95: float | None = None
    max_diff_pct: float | None = None
    diffed_shots = 0
    changed_shots = 0
    dimension_mismatches = 0
    passed_shots = 0
    total_ms = 0.0
    raw_renders: list[dict[str, Any]] = []
    render_abs_paths: list[Path] = []
    metrics_bag: dict[str, Any] = {}
    flows: list[str] = []

    for idx, shot in enumerate(shots):
        shot_name = str(shot.get("id") or shot.get("name") or shot.get("target") or f"shot-{idx + 1}")
        flows.append(shot_name)

        shot_viols = shot.get("violations") if isinstance(shot.get("violations"), list) else []
        for v in shot_viols:
            if isinstance(v, dict):
                _add_violation(v)

        if shot.get("ok", len(shot_viols) == 0):
            passed_shots += 1

        geom = shot.get("geometry") if isinstance(shot.get("geometry"), dict) else {}
        if "horizontalOverflowPx" in geom:
            ov = _as_finite_float(geom.get("horizontalOverflowPx"))
            if ov is not None:
                max_overflow_measured = max(max_overflow_measured, ov)
        css_vars = geom.get("cssVars") if isinstance(geom.get("cssVars"), dict) else {}
        for k, v in css_vars.items():
            metrics_bag[f"css_var:{k}"] = v
            metrics_bag[f"{shot_name}.css_var:{k}"] = v
        for sel in geom.get("selectors") or []:
            if not isinstance(sel, dict) or not sel.get("selector"):
                continue
            sname = str(sel["selector"])
            metrics_bag[f"selector:{sname}.found"] = bool(sel.get("found"))
            metrics_bag[f"selector:{sname}.visible"] = bool(sel.get("visible"))
            rect = sel.get("rect") if isinstance(sel.get("rect"), dict) else None
            if rect:
                for coord in ("x", "y", "width", "height"):
                    if coord in rect:
                        metrics_bag[f"selector:{sname}.{coord}"] = rect[coord]

        telem = shot.get("telemetry") if isinstance(shot.get("telemetry"), dict) else {}
        if telem:
            cls_val = _as_finite_float(telem.get("clsScore"))
            if cls_val is not None:
                max_cls_measured = cls_val if max_cls_measured is None else max(max_cls_measured, cls_val)
            if "forcedSyncLayouts" in telem:
                fsl_val = _as_finite_float(telem.get("forcedSyncLayouts"))
                if fsl_val is not None:
                    saw_fsl = True
                    total_fsl += int(fsl_val)
            fc = _as_finite_float(telem.get("frameCount"))
            p95 = _as_finite_float(telem.get("frameDeltaP95Ms"))
            if fc is not None and fc > 0 and p95 is not None:
                worst_p95 = p95 if worst_p95 is None else max(worst_p95, p95)

        diff = shot.get("diff") if isinstance(shot.get("diff"), dict) else None
        shot_diff_ratio: float | None = None
        if diff is not None:
            diffed_shots += 1
            if diff.get("dimensionMismatch"):
                dimension_mismatches += 1
            pct = _as_finite_float(diff.get("changedPercent"))
            if pct is not None:
                max_diff_pct = pct if max_diff_pct is None else max(max_diff_pct, pct)
                shot_diff_ratio = round(pct / 100.0, 6)
                if pct > 0.0:
                    changed_shots += 1

        timings = shot.get("timings") if isinstance(shot.get("timings"), dict) else {}
        t_ms = _as_finite_float(timings.get("totalMs"))
        if t_ms is not None:
            total_ms += t_ms

        ss = shot.get("screenshot") if isinstance(shot.get("screenshot"), dict) else {}
        png_path = str(ss.get("outPath") or shot.get("png_path") or shot.get("path") or "").strip()
        if png_path:
            p_obj = Path(png_path)
            resolved = p_obj if p_obj.is_absolute() or report_dir is None else (report_dir / p_obj)
            render_abs_paths.append(resolved)
            raw_renders.append({
                "name": shot_name,
                "path": png_path,
                "width": int(ss.get("width") or shot.get("width") or 0),
                "height": int(ss.get("height") or shot.get("height") or 0),
                "sha256": str(ss.get("sha256") or ""),
                "diff_ratio": shot_diff_ratio,
            })

    # Pull top-level summary fields when present (e.g., ui_proof_exec warm-web-proof.json)
    if isinstance(report, dict):
        if max_cls_measured is None and "max_cls_score" in frame_budgets:
            max_cls_measured = _as_finite_float(frame_budgets.get("max_cls_score"))
        if not saw_fsl and "total_forced_sync_layouts" in frame_budgets:
            fsl_top = _as_finite_float(frame_budgets.get("total_forced_sync_layouts"))
            if fsl_top is not None:
                saw_fsl = True
                total_fsl = int(fsl_top)
        if worst_p95 is None and "worst_p95_frame_ms" in frame_budgets:
            worst_p95 = _as_finite_float(frame_budgets.get("worst_p95_frame_ms"))
        if total_ms == 0.0:
            rep_ms = _as_finite_float(report.get("total_ms") or report.get("wall_ms"))
            if rep_ms is not None:
                total_ms = rep_ms
        for pd in report.get("pixel_diffs") or []:
            if not isinstance(pd, dict):
                continue
            pct = _as_finite_float(
                pd.get("changedPercent") if pd.get("changedPercent") is not None else pd.get("changed_percent")
            )
            if pct is not None:
                if diffed_shots == 0:
                    diffed_shots = len(report.get("pixel_diffs") or [])
                max_diff_pct = pct if max_diff_pct is None else max(max_diff_pct, pct)
                if pct > 0.0 and changed_shots == 0:
                    changed_shots += 1
        if not raw_renders and isinstance(report.get("renders"), list):
            for r in report["renders"]:
                if isinstance(r, dict):
                    raw_renders.append(r)

    if contact_sheet_path is not None and render_abs_paths:
        cs = build_contact_sheet(render_abs_paths, contact_sheet_path)
        if cs is not None:
            raw_renders.append(cs)

    def _count_kind(*kinds: str) -> int:
        kset = set(kinds)
        return sum(1 for v in all_violations if str(v.get("kind") or "") in kset)

    overlap_count = _count_kind("element-overlap")
    contrast_failures = _count_kind("contrast-fail")
    clipped_text_count = _count_kind("clipped-text")
    overflow_violations = _count_kind("horizontal-overflow")
    console_errors = _count_kind("console-error", "page-error", "runtime-hygiene", "broken-media")
    layout_shift_violations = _count_kind("layout-shift")

    specs: list[dict[str, Any]] = []
    if shots:
        specs.append({
            "name": "shots_ok",
            "op": "==",
            "actual": passed_shots,
            "expected": len(shots),
            "unit": "shots",
        })
    if max_cls_measured is not None:
        specs.append({
            "name": "cls",
            "op": "<=",
            "actual": round(max_cls_measured, 6),
            "expected": float(max_cls),
            "unit": "",
        })
    elif layout_shift_violations > 0:
        specs.append({
            "name": "layout_shift_violations",
            "op": "==",
            "actual": layout_shift_violations,
            "expected": 0,
            "unit": "violations",
        })

    specs.extend([
        {"name": "overlap_count", "op": "==", "actual": overlap_count, "expected": 0, "unit": "overlaps"},
        {"name": "contrast_failures", "op": "==", "actual": contrast_failures, "expected": 0, "unit": "failures"},
        {"name": "clipped_text_count", "op": "==", "actual": clipped_text_count, "expected": 0, "unit": "clips"},
        {
            "name": "horizontal_overflow_px",
            "op": "<=",
            "actual": round(max_overflow_measured, 3),
            "expected": float(max_overflow_px),
            "unit": "px",
        },
        {"name": "console_errors", "op": "==", "actual": console_errors, "expected": 0, "unit": "errors"},
        {
            "name": "invariant_violations",
            "op": "==",
            "actual": len(all_violations),
            "expected": 0,
            "unit": "violations",
        },
    ])

    if overflow_violations > 0 and max_overflow_measured <= max_overflow_px:
        specs.append({
            "name": "horizontal_overflow_violations",
            "op": "==",
            "actual": overflow_violations,
            "expected": 0,
            "unit": "violations",
        })

    if saw_fsl:
        specs.append({
            "name": "forced_sync_layouts",
            "op": "<=",
            "actual": total_fsl,
            "expected": int(max_fsl),
            "unit": "layouts",
        })

    effective_p95_budget = max_p95_frame_ms
    if effective_p95_budget is None:
        fb_budget = _as_finite_float(frame_budgets.get("budget_p95_frame_ms"))
        if fb_budget is not None and fb_budget > 0:
            effective_p95_budget = fb_budget
    if effective_p95_budget is not None and worst_p95 is not None:
        specs.append({
            "name": "p95_frame_ms",
            "op": "<=",
            "actual": round(worst_p95, 2),
            "expected": float(effective_p95_budget),
            "unit": "ms",
        })

    if max_pixel_diff_pct is not None:
        specs.append({
            "name": "max_pixel_diff_pct",
            "op": "<=",
            "actual": round(max_diff_pct, 4) if max_diff_pct is not None else None,
            "expected": float(max_pixel_diff_pct),
            "unit": "%",
        })
    elif diffed_shots > 0 and dimension_mismatches > 0:
        specs.append({
            "name": "dimension_mismatches",
            "op": "==",
            "actual": dimension_mismatches,
            "expected": 0,
            "unit": "mismatches",
        })

    # Populate metrics bag for any extra custom assertions
    metrics_bag.update({
        "cls": max_cls_measured,
        "overlap_count": overlap_count,
        "contrast_failures": contrast_failures,
        "clipped_text_count": clipped_text_count,
        "horizontal_overflow_px": max_overflow_measured,
        "console_errors": console_errors,
        "forced_sync_layouts": total_fsl if saw_fsl else None,
        "p95_frame_ms": worst_p95,
        "max_pixel_diff_pct": max_diff_pct,
        "invariant_violations": len(all_violations),
    })

    if extra_assertions:
        specs.extend(extra_assertions)

    evaluation = evaluate_assertions(specs, metrics_bag)
    renders, captures = normalize_renders(raw_renders, base_dir=report_dir)
    duration_s = round(total_ms / 1000.0, 2) if total_ms > 0 else None

    return build_math_proof_record(
        repo=repo,
        pr=pr,
        head=head,
        runner=runner,
        evaluation=evaluation,
        renders=renders,
        captures=captures,
        suite=suite,
        base_sha=base_sha,
        flows=flows or [runner],
        changed=changed_shots,
        diffed=diffed_shots > 0,
        invariants_passed=len(all_violations) == 0 and evaluation["passed"],
        pushed_at=pushed_at,
        push_to_proof_s=push_to_proof_s,
        duration_s=duration_s,
        now=now,
    )


# ---------------------------------------------------------------------------
# Swift test log / JSONL parser & runner (`from-swift-test`)
# ---------------------------------------------------------------------------


def parse_swift_math_proof_lines(text: str) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Parse `CMUX_MATH_PROOF:` and `CMUX_MATH_PROOF_RENDER:` lines (or bare JSONL lines)."""
    assertions: list[dict[str, Any]] = []
    renders: list[dict[str, Any]] = []

    for raw_line in (text or "").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        payload_str: str | None = None
        forced_kind: str | None = None

        idx_render = line.find(SWIFT_RENDER_PREFIX)
        idx_assert = line.find(SWIFT_ASSERTION_PREFIX)

        if idx_render != -1:
            payload_str = line[idx_render + len(SWIFT_RENDER_PREFIX) :].strip()
            forced_kind = "render"
        elif idx_assert != -1:
            payload_str = line[idx_assert + len(SWIFT_ASSERTION_PREFIX) :].strip()
            forced_kind = "assertion"
        elif line.startswith("{") and line.endswith("}"):
            payload_str = line

        if not payload_str:
            continue
        try:
            obj = json.loads(payload_str)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue

        kind = forced_kind or str(obj.get("kind") or "")
        if kind == "render" or ("path" in obj and "op" not in obj):
            renders.append(obj)
        elif kind == "assertion" or ("name" in obj and "op" in obj):
            assertions.append(obj)

    return assertions, renders


_OFFSCREEN_BOUND_RE = re.compile(r"^\s*(>=|<=|!=|==|>|<)\s*(.+?)\s*$")


def _parse_offscreen_scalar(raw: Any) -> Any:
    if isinstance(raw, (bool, int, float)) or raw is None:
        return raw
    s = str(raw).strip()
    if not s:
        return ""
    if s.lower() == "true":
        return True
    if s.lower() == "false":
        return False
    if s.lower() in NON_FINITE_STRINGS:
        return s
    try:
        if re.fullmatch(r"[+-]?\d+", s):
            return int(s)
        f = float(s)
        if math.isfinite(f):
            return f
    except ValueError:
        pass
    return s


def parse_offscreen_proof_manifest(
    manifest: Path | dict[str, Any],
    *,
    base_dir: Path | None = None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Parse a `CMUX_OFFSCREEN_PROOF_DIR` `*.manifest.json` (`cmux.math_proof.v1`) emitted by
    `OffscreenProofSession.writeManifest` into `(assertion_specs, raw_renders)` compatible with
    `evaluate_assertions` and `normalize_renders`.
    """
    if isinstance(manifest, Path):
        doc = json.loads(manifest.read_text(encoding="utf-8"))
        manifest_dir = base_dir or manifest.parent
    elif isinstance(manifest, dict):
        doc = manifest
        manifest_dir = base_dir
    else:
        raise ValueError("offscreen manifest must be a Path or JSON object")

    if not isinstance(doc, dict):
        raise ValueError("offscreen manifest must decode to a JSON object")

    suite_name = str(doc.get("suite") or "OffscreenViewRenderProofTests").strip()
    specs: list[dict[str, Any]] = []
    for item in doc.get("assertions") or []:
        if not isinstance(item, dict):
            continue
        name = str(item.get("name") or "").strip()
        if not name:
            continue
        unit = str(item.get("unit") or "").strip()
        raw_expected = item.get("expected")
        raw_actual = item.get("actual")
        manifest_passed = item.get("passed")

        op = str(item.get("op") or "").strip()
        expected_val: Any = raw_expected
        if not op:
            exp_str = str(raw_expected or "").strip()
            m = _OFFSCREEN_BOUND_RE.match(exp_str)
            if m:
                op = m.group(1)
                expected_val = _parse_offscreen_scalar(m.group(2))
            else:
                op = "=="
                expected_val = _parse_offscreen_scalar(raw_expected)
        else:
            expected_val = _parse_offscreen_scalar(raw_expected)

        actual_val = _parse_offscreen_scalar(raw_actual)
        spec: dict[str, Any] = {
            "name": name,
            "op": op,
            "actual": actual_val,
            "expected": expected_val,
            "unit": unit,
            "source": suite_name,
        }
        # Never allow a manifest that recorded passed=False to evaluate as passed if string parsing differed.
        if manifest_passed is False:
            ev = evaluate_assertion(spec)
            if ev["passed"]:
                spec = {
                    "name": name,
                    "op": "==",
                    "actual": False,
                    "expected": True,
                    "unit": unit,
                    "source": suite_name,
                }
        specs.append(spec)

    raw_renders: list[dict[str, Any]] = []
    for item in doc.get("renders") or []:
        if not isinstance(item, dict):
            continue
        raw_path = str(item.get("path") or "").strip()
        if not raw_path:
            continue
        label = str(item.get("label") or item.get("name") or Path(raw_path).stem).strip()
        appearance = str(item.get("appearance") or "").strip()
        rname = f"{label}-{appearance}" if appearance and not label.endswith(f"-{appearance}") else label
        p_obj = Path(raw_path)
        if not p_obj.is_absolute() and manifest_dir is not None:
            raw_path = str((manifest_dir / p_obj).resolve())
        raw_renders.append({
            "name": rname,
            "path": raw_path,
            "width": int(item.get("widthPx") or item.get("width") or 0),
            "height": int(item.get("heightPx") or item.get("height") or 0),
        })

    return specs, raw_renders


def run_swift_math_proof_tests(
    *,
    test_filter: str,
    package_path: Path = DEFAULT_SWIFT_PACKAGE,
    jsonl_out: Path | None = None,
    renders_dir: Path | None = None,
    test_product: str | None = None,
    skip_build: bool = False,
    extra_args: list[str] | None = None,
    timeout_s: int = 300,
) -> dict[str, Any]:
    """Execute `swift test --filter ...` with `CMUX_MATH_PROOF_OUT` enabled and return raw outputs + timing."""
    tmp_dir: tempfile.TemporaryDirectory[str] | None = None
    if jsonl_out is None:
        tmp_dir = tempfile.TemporaryDirectory(prefix="cmux-math-proof-")
        base = Path(tmp_dir.name)
        jsonl_path = base / "math-proof.jsonl"
        rdir = renders_dir or (base / "renders")
    else:
        jsonl_path = Path(jsonl_out).resolve()
        jsonl_path.parent.mkdir(parents=True, exist_ok=True)
        if jsonl_path.exists():
            jsonl_path.unlink()
        rdir = Path(renders_dir).resolve() if renders_dir else (jsonl_path.parent / "renders")

    rdir.mkdir(parents=True, exist_ok=True)

    env = dict(os.environ)
    env["CMUX_MATH_PROOF_OUT"] = str(jsonl_path)
    env["CMUX_MATH_PROOF_RENDERS_DIR"] = str(rdir)

    cmd = ["swift", "test", "--package-path", str(package_path)]
    if skip_build:
        cmd.append("--skip-build")
    if test_product:
        cmd += ["--test-product", test_product]
    cmd += ["--filter", test_filter]
    if extra_args:
        cmd.extend(extra_args)

    t0 = time.monotonic()
    done = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False, timeout=timeout_s)
    elapsed_s = round(time.monotonic() - t0, 2)

    jsonl_text = jsonl_path.read_text(encoding="utf-8") if jsonl_path.is_file() else ""
    combined_log = (done.stdout or "") + "\n" + (done.stderr or "")

    # Prefer the structured JSONL file when present; fall back to stdout/stderr parsing.
    if jsonl_text.strip():
        specs, raw_renders = parse_swift_math_proof_lines(jsonl_text)
    else:
        specs, raw_renders = parse_swift_math_proof_lines(combined_log)

    return {
        "cmd": cmd,
        "returncode": done.returncode,
        "duration_s": elapsed_s,
        "stdout": done.stdout or "",
        "stderr": done.stderr or "",
        "assertions_raw": specs,
        "renders_raw": raw_renders,
        "renders_dir": rdir,
        "_tmp_dir": tmp_dir,
    }


def from_swift_test_data(
    *,
    assertion_specs: list[dict[str, Any]],
    raw_renders: list[dict[str, Any]] | None,
    repo: str,
    pr: int,
    head: str,
    suite: str = DEFAULT_SUITE,
    base_sha: str = "",
    runner: str = "swift-test",
    exit_code: int = 0,
    duration_s: float | None = None,
    test_filter: str = "",
    base_dir: Path | None = None,
    contact_sheet_path: Path | None = None,
    pushed_at: float | None = None,
    push_to_proof_s: float | None = None,
    now: float | None = None,
) -> dict[str, Any]:
    """Evaluate parsed Swift math-proof assertions and build a verified `cmux-proof-record`."""
    specs = list(assertion_specs)
    if exit_code != 0:
        specs.append({
            "name": "swift_test_exit_code",
            "op": "==",
            "actual": int(exit_code),
            "expected": 0,
            "unit": "",
            "source": test_filter or "swift test",
        })

    evaluation = evaluate_assertions(specs)
    render_inputs = list(raw_renders or [])

    if contact_sheet_path is not None and render_inputs:
        paths = []
        for item in render_inputs:
            p = str(item.get("path") or "").strip()
            if p:
                p_obj = Path(p)
                paths.append(p_obj if p_obj.is_absolute() or base_dir is None else (base_dir / p_obj))
        cs = build_contact_sheet(paths, contact_sheet_path)
        if cs is not None:
            render_inputs.append(cs)

    renders, captures = normalize_renders(render_inputs, base_dir=base_dir)
    flows = (
        [test_filter]
        if test_filter
        else sorted({str(a.get("source") or a.get("name") or "") for a in evaluation["assertions"] if a.get("source") or a.get("name")})
    )

    run_entry: dict[str, Any] = {
        "name": f"swift-test:{test_filter}" if test_filter else runner,
        "result": "pass" if (exit_code == 0 and evaluation["passed"]) else "fail",
    }
    if duration_s is not None:
        run_entry["seconds"] = round(float(duration_s), 2)
    if exit_code != 0:
        run_entry["note"] = f"swift test exited {exit_code}"
    elif evaluation["checked"] == 0:
        run_entry["note"] = "no CMUX_MATH_PROOF assertions were emitted"
    elif evaluation["failed"] > 0:
        bad = [str(a["name"]) for a in evaluation["assertions"] if not a["passed"]][:5]
        run_entry["note"] = f"{evaluation['failed']}/{evaluation['checked']} assertions failed: {', '.join(bad)}"

    return build_math_proof_record(
        repo=repo,
        pr=pr,
        head=head,
        runner=runner,
        evaluation=evaluation,
        renders=renders,
        captures=captures,
        suite=suite,
        base_sha=base_sha,
        flows=flows or [runner],
        runs=[run_entry],
        changed=0,
        diffed=False,
        invariants_passed=exit_code == 0 and evaluation["passed"],
        pushed_at=pushed_at,
        push_to_proof_s=push_to_proof_s,
        duration_s=duration_s,
        now=now,
    )


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def _add_record_args(parser: argparse.ArgumentParser, *, default_runner: str) -> None:
    parser.add_argument("--repo", default="manaflow-ai/cmux", help="Repository OWNER/NAME")
    parser.add_argument("--pr", type=int, default=0, help="Pull request number")
    parser.add_argument("--head", required=True, help="40-char head commit SHA")
    parser.add_argument("--base-sha", default="", help="Optional base commit SHA")
    parser.add_argument("--suite", default=DEFAULT_SUITE, help=f"Proof record suite (default: {DEFAULT_SUITE})")
    parser.add_argument("--runner", default=default_runner, help=f"Runner identifier (default: {default_runner})")
    parser.add_argument("--pushed-at", type=float, default=None, help="Optional push epoch timestamp")
    parser.add_argument("--push-to-proof-s", type=float, default=None, help="Optional push-to-proof duration in seconds")
    parser.add_argument("--out", type=Path, default=None, help="Optional path to write proof record JSON")
    parser.add_argument("--markdown-out", type=Path, default=None, help="Optional path to write rendered PR comment Markdown")
    parser.add_argument("--render-base-url", default="", help="Optional base URL prefix for rendered PNG links in Markdown")
    parser.add_argument("--contact-sheet", type=Path, default=None, help="Optional output path for a stitched PNG contact sheet")
    parser.add_argument("--no-fail-exit", action="store_true", help="Exit 0 even when verdict is fail")
    parser.add_argument("--quiet", action="store_true", help="Do not print record JSON to stdout")


def _emit_outputs(record: dict[str, Any], args: argparse.Namespace) -> int:
    text = json.dumps(record, indent=2, sort_keys=True) + "\n"
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(text, encoding="utf-8")
    if args.markdown_out is not None:
        md = render_markdown(record, render_base_url=args.render_base_url)
        args.markdown_out.parent.mkdir(parents=True, exist_ok=True)
        args.markdown_out.write_text(md, encoding="utf-8")
    if not args.quiet:
        sys.stdout.write(text)
    if record.get("verdict") != "pass" and not args.no_fail_exit:
        return 1
    return 0


def _cmd_evaluate(args: argparse.Namespace) -> int:
    spec_doc = json.loads(args.spec.read_text(encoding="utf-8"))
    if isinstance(spec_doc, list):
        specs = spec_doc
        metrics: dict[str, Any] = {}
        raw_renders: list[dict[str, Any]] = []
        flows: list[str] | None = None
        runner = args.runner
    elif isinstance(spec_doc, dict):
        specs = list(spec_doc.get("assertions") or [])
        metrics = dict(spec_doc.get("metrics") or {})
        raw_renders = list(spec_doc.get("renders") or [])
        flows = list(spec_doc["flows"]) if isinstance(spec_doc.get("flows"), list) else None
        runner = str(spec_doc.get("runner") or args.runner)
    else:
        raise ValueError("--spec must be a JSON object or list of assertions")

    if args.metrics is not None:
        m_doc = json.loads(args.metrics.read_text(encoding="utf-8"))
        if not isinstance(m_doc, dict):
            raise ValueError("--metrics must be a JSON object")
        metrics.update(m_doc)

    if args.contact_sheet is not None and raw_renders:
        base = args.spec.parent
        paths = [
            Path(str(r["path"])) if Path(str(r["path"])).is_absolute() else (base / str(r["path"]))
            for r in raw_renders
            if isinstance(r, dict) and r.get("path")
        ]
        cs = build_contact_sheet(paths, args.contact_sheet)
        if cs is not None:
            raw_renders.append(cs)

    evaluation = evaluate_assertions(specs, metrics)
    renders, captures = normalize_renders(raw_renders, base_dir=args.spec.parent)
    record = build_math_proof_record(
        repo=args.repo,
        pr=args.pr,
        head=args.head,
        runner=runner,
        evaluation=evaluation,
        renders=renders,
        captures=captures,
        suite=args.suite,
        base_sha=args.base_sha,
        flows=flows,
        pushed_at=args.pushed_at,
        push_to_proof_s=args.push_to_proof_s,
        duration_s=args.duration_s,
    )
    return _emit_outputs(record, args)


def _cmd_from_warm_web(args: argparse.Namespace) -> int:
    report = json.loads(args.report.read_text(encoding="utf-8"))
    extra: list[dict[str, Any]] | None = None
    if args.extra_assertions is not None:
        loaded = json.loads(args.extra_assertions.read_text(encoding="utf-8"))
        if isinstance(loaded, dict) and isinstance(loaded.get("assertions"), list):
            extra = loaded["assertions"]
        elif isinstance(loaded, list):
            extra = loaded
        else:
            raise ValueError('--extra-assertions must be a JSON array or {"assertions": [...]}')

    record = from_warm_web_report(
        report,
        repo=args.repo,
        pr=args.pr,
        head=args.head,
        suite=args.suite,
        base_sha=args.base_sha,
        runner=args.runner,
        max_cls=args.max_cls,
        max_overflow_px=args.max_overflow_px,
        max_fsl=args.max_fsl,
        max_pixel_diff_pct=args.max_pixel_diff_pct,
        max_p95_frame_ms=args.max_p95_frame_ms,
        extra_assertions=extra,
        report_dir=args.report.parent,
        contact_sheet_path=args.contact_sheet,
        pushed_at=args.pushed_at,
        push_to_proof_s=args.push_to_proof_s,
    )
    return _emit_outputs(record, args)


def _cmd_from_swift_test(args: argparse.Namespace) -> int:
    if bool(args.input) == bool(args.filter):
        raise ValueError("from-swift-test requires exactly one of --input or --filter")

    tmp_holder = None
    try:
        if args.filter:
            run_res = run_swift_math_proof_tests(
                test_filter=args.filter,
                package_path=args.package_path,
                jsonl_out=args.jsonl_out,
                renders_dir=args.renders_dir,
                test_product=args.test_product,
                skip_build=args.skip_build,
                extra_args=args.swift_arg,
                timeout_s=args.timeout_s,
            )
            tmp_holder = run_res.get("_tmp_dir")
            record = from_swift_test_data(
                assertion_specs=run_res["assertions_raw"],
                raw_renders=run_res["renders_raw"],
                repo=args.repo,
                pr=args.pr,
                head=args.head,
                suite=args.suite,
                base_sha=args.base_sha,
                runner=args.runner,
                exit_code=run_res["returncode"],
                duration_s=run_res["duration_s"],
                test_filter=args.filter,
                base_dir=run_res["renders_dir"],
                contact_sheet_path=args.contact_sheet,
                pushed_at=args.pushed_at,
                push_to_proof_s=args.push_to_proof_s,
            )
        else:
            raw_text = "\n".join(Path(p).read_text(encoding="utf-8") for p in args.input)
            specs, raw_renders = parse_swift_math_proof_lines(raw_text)
            record = from_swift_test_data(
                assertion_specs=specs,
                raw_renders=raw_renders,
                repo=args.repo,
                pr=args.pr,
                head=args.head,
                suite=args.suite,
                base_sha=args.base_sha,
                runner=args.runner,
                exit_code=args.exit_code,
                duration_s=args.duration_s,
                test_filter=args.test_name or "",
                base_dir=Path(args.input[0]).parent,
                contact_sheet_path=args.contact_sheet,
                pushed_at=args.pushed_at,
                push_to_proof_s=args.push_to_proof_s,
            )
        return _emit_outputs(record, args)
    finally:
        if tmp_holder is not None:
            tmp_holder.cleanup()


def _cmd_render_markdown(args: argparse.Namespace) -> int:
    if str(args.input) == "-":
        raw = sys.stdin.read()
    else:
        raw = Path(args.input).read_text(encoding="utf-8")
    record = json.loads(raw)
    if not isinstance(record, dict):
        raise ValueError("input record must be a JSON object")
    md = render_markdown(record, render_base_url=args.render_base_url)
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(md, encoding="utf-8")
    else:
        sys.stdout.write(md)
    return 0


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description="Direct render + mathematical proof runner for cmux-next.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_eval = sub.add_parser("evaluate", help="Evaluate assertion specs against measured metrics.")
    p_eval.add_argument("--spec", type=Path, required=True, help="JSON file with assertions (and optional metrics/renders)")
    p_eval.add_argument("--metrics", type=Path, default=None, help="Optional JSON file of measured metric key/values")
    p_eval.add_argument("--duration-s", type=float, default=None, help="Optional verification duration in seconds")
    _add_record_args(p_eval, default_runner="direct-math")
    p_eval.set_defaults(func=_cmd_evaluate)

    p_web = sub.add_parser("from-warm-web", help="Convert a visual-proof-daemon report into a math-proof record.")
    p_web.add_argument("--report", type=Path, required=True, help="visual-proof-daemon or warm-web-proof JSON report")
    p_web.add_argument("--max-cls", type=float, default=0.01, help="Maximum allowed CLS score (default: 0.01)")
    p_web.add_argument("--max-overflow-px", type=float, default=0.0, help="Maximum horizontal overflow in px (default: 0.0)")
    p_web.add_argument("--max-fsl", type=int, default=0, help="Maximum forced synchronous layouts (default: 0)")
    p_web.add_argument("--max-pixel-diff-pct", type=float, default=None, help="Optional upper bound on changed pixel percent")
    p_web.add_argument("--max-p95-frame-ms", type=float, default=None, help="Optional upper bound on p95 frame delta in ms")
    p_web.add_argument("--extra-assertions", type=Path, default=None, help="Optional JSON file of extra assertions")
    _add_record_args(p_web, default_runner="warm-web-daemon")
    p_web.set_defaults(func=_cmd_from_warm_web)

    p_swift = sub.add_parser("from-swift-test", help="Run or parse a fast `swift test --filter` math-proof lane.")
    p_swift.add_argument("--input", nargs="+", default=None, help="Log or JSONL file(s) containing CMUX_MATH_PROOF lines")
    p_swift.add_argument("--filter", default=None, help="Run `swift test --filter PATTERN` directly with CMUX_MATH_PROOF_OUT")
    p_swift.add_argument("--package-path", type=Path, default=DEFAULT_SWIFT_PACKAGE, help="SwiftPM package path")
    p_swift.add_argument("--jsonl-out", type=Path, default=None, help="Optional path to persist emitted JSONL")
    p_swift.add_argument("--renders-dir", type=Path, default=None, help="Optional directory to persist rendered PNGs")
    p_swift.add_argument("--test-product", default=None, help="Optional SwiftPM --test-product name for fast single-target runs")
    p_swift.add_argument("--skip-build", action="store_true", help="Pass --skip-build to `swift test` when build is already warm")
    p_swift.add_argument("--swift-arg", action="append", default=[], help="Extra argument forwarded to `swift test`")
    p_swift.add_argument("--timeout-s", type=int, default=300, help="Timeout for `swift test` in seconds")
    p_swift.add_argument("--exit-code", type=int, default=0, help="Swift test exit code when using --input")
    p_swift.add_argument("--duration-s", type=float, default=None, help="Wall-clock seconds when using --input")
    p_swift.add_argument("--test-name", default="", help="Optional test/filter label when using --input")
    _add_record_args(p_swift, default_runner="swift-test")
    p_swift.set_defaults(func=_cmd_from_swift_test)

    p_md = sub.add_parser("render-markdown", help="Render a math-proof record JSON into a PR comment.")
    p_md.add_argument("input", help="Path to math-proof record JSON, or '-' for stdin")
    p_md.add_argument("--out", type=Path, default=None, help="Optional output path (defaults to stdout)")
    p_md.add_argument("--render-base-url", default="", help="Optional base URL prefix for rendered PNG links")
    p_md.set_defaults(func=_cmd_render_markdown)

    return ap


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except Exception as exc:
        print(f"ui_proof_math error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
