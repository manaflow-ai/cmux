# SPDX-License-Identifier: MIT
"""Per-call and per-trial cost metrics: where an attempt's time and tokens go.

Each tool call gets: tool name, argument size, latency (the agent emitted the
tool_use to the tool_result arriving, from line arrival times), the model's
think time before it, result text bytes, images (pixel size, base64 bytes, an
estimate of their input tokens), and outcome flags ("No change"/no_effect,
a repeat of the previous identical acting call, an error).
"""

from __future__ import annotations

import base64
import json
import math
import re
import struct

from .routing_metrics import qualified_name, route_summary

ACTING = {"click", "type_text", "press_key", "hotkey", "scroll", "drag", "set_value",
          "perform_action", "invoke_menu", "move_cursor", "move_pointer", "launch_app", "set_window_frame",
          "dismiss_alert", "batch"}
OBSERVING = {"screenshot", "get_ui_tree", "list_windows", "list_apps", "wait", "status"}
NO_EFFECT_RE = re.compile(r"(\bno[ _]effect\b|\bNo change\b)", re.I)


def base_name(name: str) -> str:
    name = name.split("__")[-1].split(".")[-1]
    return name[3:] if name.startswith("cu_") else name


_JPEG_SOF_MARKERS = frozenset({0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF})


def _jpeg_size(head: bytes) -> tuple[int | None, int | None]:
    i = 2
    n = len(head)
    while i + 9 < n:
        if head[i] != 0xFF:
            i += 1
            continue
        marker = head[i + 1]
        if marker in _JPEG_SOF_MARKERS:
            h, w = struct.unpack(">HH", head[i + 5:i + 9])
            return w, h
        seg = struct.unpack(">H", head[i + 2:i + 4])[0]
        i += 2 + seg
    return None, None


def _b64_prefix(b64: str, limit: int) -> bytes | None:
    chunk = b64[:limit]
    pad = (-len(chunk)) & 3
    if pad:
        chunk += "=" * pad
    try:
        return base64.b64decode(chunk, validate=False)
    except (ValueError, TypeError):
        return None


def image_size(b64: str) -> tuple[int | None, int | None]:
    """Pixel width and height from a PNG or JPEG header (first few KB only)."""
    if b64.startswith("iVBORw0KGgo"):
        head = _b64_prefix(b64, 32)
        if head is not None and head[:8] == b"\x89PNG\r\n\x1a\n" and len(head) >= 24:
            return struct.unpack(">II", head[16:24])
    elif b64.startswith("UklGR"):
        head = _b64_prefix(b64, 44)
        if head is not None and head[:4] == b"RIFF" and head[8:12] == b"WEBP" and head[12:16] == b"VP8X" and len(head) >= 30:
            w = 1 + int.from_bytes(head[24:27], "little")
            h = 1 + int.from_bytes(head[27:30], "little")
            return w, h
    elif b64.startswith("/9j/"):
        head = _b64_prefix(b64, 6000)
        if head is not None and head[:2] == b"\xff\xd8":
            w, h = _jpeg_size(head)
            if w is not None:
                return w, h
            if len(b64) <= 6000:
                return None, None
    head = _b64_prefix(b64, 65536)
    if head is None:
        return None, None
    if head[:8] == b"\x89PNG\r\n\x1a\n" and len(head) >= 24:
        return struct.unpack(">II", head[16:24])
    if head[:2] == b"\xff\xd8":
        return _jpeg_size(head)
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP" and head[12:16] == b"VP8X" and len(head) >= 30:
        w = 1 + int.from_bytes(head[24:27], "little")
        h = 1 + int.from_bytes(head[27:30], "little")
        return w, h
    return None, None


def est_image_tokens(w: int | None, h: int | None) -> int | None:
    """Anthropic's published estimate: tokens ~= w*h/750 after the API downsizes
    the image to a long edge of at most 1568 px and about 1.15 megapixels."""
    if not w or not h:
        return None
    scale = min(1.0, 1568 / max(w, h), math.sqrt(1_150_000 / (w * h)))
    return int(round((w * scale) * (h * scale) / 750))


IMAGE_PLACEHOLDER_RE = re.compile(r"<([0-9]+) base64 bytes(?:; ([0-9]+)x([0-9]+))?>")


def _image_measurement(data: str) -> tuple[int, int | None, int | None]:
    """Original encoded length and dimensions, even after stream redaction."""
    match = IMAGE_PLACEHOLDER_RE.fullmatch(data)
    if match:
        size, width, height = match.groups()
        return int(size), int(width) if width else None, int(height) if height else None
    w, h = image_size(data) if data else (None, None)
    return len(data), w, h


def describe_images(blocks: list) -> list[dict]:
    out = []
    for b in blocks:
        if not isinstance(b, dict) or b.get("type") != "image":
            continue
        src = b.get("source") or {}
        data = src.get("data") if isinstance(src, dict) else None
        data = data or b.get("data") or ""
        size, w, h = _image_measurement(data if isinstance(data, str) else "")
        out.append({"w": w, "h": h, "b64_bytes": size,
                    "media": (src.get("media_type") if isinstance(src, dict) else None) or b.get("mimeType"),
                    "est_tokens": est_image_tokens(w, h)})
    return out


def strip_images(line: str) -> str:
    """Replace typed image data with its encoded length and known dimensions."""
    if '"data"' not in line or '"image"' not in line:
        return line
    try:
        ev = json.loads(line)
    except ValueError:
        return line

    changed = False

    def strip_payload(obj):
        nonlocal changed
        data = obj.get("data")
        if isinstance(data, str) and not IMAGE_PLACEHOLDER_RE.fullmatch(data):
            size, w, h = _image_measurement(data)
            dimensions = f"; {w}x{h}" if w is not None and h is not None else ""
            obj["data"] = f"<{size} base64 bytes{dimensions}>"
            changed = True

    def walk(o):
        if isinstance(o, dict):
            if o.get("type") == "image":
                src = o.get("source")
                if isinstance(src, dict):
                    strip_payload(src)
                strip_payload(o)
            for v in o.values():
                walk(v)
        elif isinstance(o, list):
            for v in o:
                walk(v)
    walk(ev)
    return json.dumps(ev) if changed else line


def annotate_repeats(calls: list[dict]) -> None:
    """Count repeated acting attempts with the same qualified tool and arguments.

    Same-server observations can intervene. Other or opaque calls break the
    chain because their effects are unknown. Repetition alone says nothing
    about whether either attempt succeeded or was necessary.
    """
    prev = None
    for c in calls:
        server, tool = qualified_name(c.get("name", ""))
        name = base_name(tool)
        if name not in ACTING:
            c.pop("repeat", None)
            if name not in OBSERVING or (prev is not None and server != prev[0]):
                prev = None
            continue
        key = (server, tool, json.dumps(c.get("args", {}), sort_keys=True))
        c["repeat"] = key == prev
        prev = key


def trial_summary(calls: list[dict], turn_usage: list[dict]) -> dict:
    """Totals for one trial (written into its results row)."""
    lat = [c["latency_s"] for c in calls if c.get("latency_s") is not None]
    think = [c["think_s"] for c in calls if c.get("think_s") is not None]
    imgs = [i for c in calls for i in c.get("images", [])]
    fresh = sum((u.get("input_tokens") or 0) + (u.get("cache_creation_input_tokens") or 0) for u in turn_usage)
    img_tokens = sum(i.get("est_tokens") or 0 for i in imgs)
    names = [base_name(c.get("name", "")) for c in calls]
    relooks = sum(1 for a, b in zip(names, names[1:]) if a in ACTING and b in OBSERVING)
    return {
        **route_summary(calls),
        "tool_time_s": round(sum(lat), 2), "think_time_s": round(sum(think), 2),
        "images": len(imgs), "image_b64_bytes": sum(i["b64_bytes"] for i in imgs),
        "image_est_tokens": img_tokens,
        "result_text_bytes": sum(c.get("result_bytes") or 0 for c in calls),
        "no_effect": sum(1 for c in calls if c.get("no_effect")),
        "repeats": sum(1 for c in calls if c.get("repeat")),
        "repeat_metric_version": 2,
        "tool_errors": sum(1 for c in calls if c.get("is_error")),
        "not_offered": sum(1 for c in calls if c.get("not_offered")),
        "relooks_after_action": relooks,
        "fresh_input_tokens": fresh,
        "cache_read_tokens": sum(u.get("cache_read_input_tokens") or 0 for u in turn_usage),
        "tools": dict(sorted({n: names.count(n) for n in set(names)}.items())),
    }


def no_effect(name: str, body: str, fields: dict) -> bool:
    """Prefer explicit outcomes to prose; unchanged is compatible with uncertain
    and confirmed actions. Use the older text heuristic only without an outcome."""
    if base_name(name) not in ACTING:
        return False
    outcome = fields.get("outcome")
    if isinstance(outcome, str) and outcome:
        return "no_effect" in outcome.split(",")
    return bool(NO_EFFECT_RE.search(body))


def result_fields(body: str) -> dict:
    """What a cmux CU result reports about itself: outcome, the settle wait (state.waited_ms,
    state.settle, state.unchanged), and the bytes of text after the JSON head (the outline)."""
    out: dict = {}
    text = (body or "").lstrip()
    if not text.startswith("{"):
        return out
    try:
        head, end = json.JSONDecoder().raw_decode(text)
    except ValueError:
        return out
    if not isinstance(head, dict):
        return out
    st = head.get("state") if isinstance(head.get("state"), dict) else {}
    out["outcome"] = head.get("outcome")
    out["waited_ms"] = st.get("waited_ms")
    out["settle"] = st.get("settle")
    out["unchanged"] = st.get("unchanged", head.get("unchanged"))
    timing = head.get("timing") if isinstance(head.get("timing"), dict) else {}
    enc = timing.get("encode_ms", head.get("encode_ms"))
    out["encode_ms"] = enc if isinstance(enc, (int, float)) else None
    if isinstance(head.get("results"), list):  # batch: the steps' own waits
        waits = [r.get("waited_ms") or (r.get("state") or {}).get("waited_ms") for r in head["results"]
                 if isinstance(r, dict)]
        waits = [w for w in waits if isinstance(w, (int, float))]
        if waits and out["waited_ms"] is None:
            out["waited_ms"] = sum(waits)
        out["outcome"] = out["outcome"] or ",".join(sorted({str(r.get("outcome")) for r in head["results"]
                                                              if isinstance(r, dict) and r.get("outcome")}))
    out["head_bytes"] = len(text[:end].encode())
    out["outline_bytes"] = len(text[end:].encode())
    return out
