#!/usr/bin/env python3
"""Converts the vendored Chromium vector icons into a cmux icon source batch.

Chromium draws its browser UI from `.icon` files (ui/gfx/vector_icon_types.h): a list of path
commands on a square canvas (16, 20 or 24 dp), filled in the icon color. design/icons/chromium/
vendors the exact upstream files cmux's browser chrome uses, pinned to one revision
(manifest.json), with Chromium's LICENSE (BSD-3-Clause). This script turns each into one entry of
design/icons/source/chromium.json, so scripts/icons/build_pack.py puts it in the one pack that the
native app and the web views both draw:

- each command maps 1:1 onto SVG path syntax (R_ commands become relative ones, ARC_TO is A,
  CUBIC_TO_SHORTHAND is S), and the canvas scales to the 24-unit grid, so an icon drawn at N points
  is Chrome's icon at N dp;
- the fill rule is Chrome's: even-odd unless the representation says FILL_RULE_NONZERO;
- Line and Solid are the same drawing, since Chrome has one form;
- an entry with "fit" N is scaled about its ink so the ink's longer side is N grid units, and its
  ink is centered on the grid. The toolbar's glyphs share the back arrow's 14.4 (Chrome draws its
  arrows 12 dp on a 20 dp canvas, but its puzzle, star and downloads 16 dp and off center), so every
  toolbar glyph has one ink box at any drawing size (Leo 2026-11-07: "Why is the puzzle icon so
  ... big?").

Run it after changing manifest.json or a vendored file, then run build_pack.py. --check fails when
chromium.json is out of date.
"""
import argparse
import importlib.util
import json
import os
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
VENDOR = REPO / "design" / "icons" / "chromium"
OUTPUT = REPO / "design" / "icons" / "source" / "chromium.json"
GRID = 24
# The canvas of an .icon file without CANVAS_DIMENSIONS (gfx::kReferenceSizeDip).
DEFAULT_CANVAS = 48

# .icon command -> (SVG letter, argument count).
COMMANDS = {
    "MOVE_TO": ("M", 2), "R_MOVE_TO": ("m", 2),
    "LINE_TO": ("L", 2), "R_LINE_TO": ("l", 2),
    "H_LINE_TO": ("H", 1), "R_H_LINE_TO": ("h", 1),
    "V_LINE_TO": ("V", 1), "R_V_LINE_TO": ("v", 1),
    "CUBIC_TO": ("C", 6), "R_CUBIC_TO": ("c", 6),
    "CUBIC_TO_SHORTHAND": ("S", 4), "R_CUBIC_TO_SHORTHAND": ("s", 4),
    "ARC_TO": ("A", 7), "R_ARC_TO": ("a", 7),
    "CLOSE": ("Z", 0),
}
# Commands that change how the path draws but have no SVG path equivalent: only the fill rule and
# NEW_PATH are supported; anything else (strokes, colors, clips, transitions) is refused so it is
# never dropped.
FILL_RULE = "FILL_RULE_NONZERO"
# Starts another path of the same icon (drawn in the same color here).
NEW_PATH = "NEW_PATH"
# Metadata with no effect on the drawing here: FLIPS_IN_RTL mirrors the icon in right-to-left
# layouts, which cmux's browser chrome does not mirror.
IGNORED = {"FLIPS_IN_RTL"}


_COMMENT_RE = re.compile(r"//[^\n]*")
_SPLIT_RE = re.compile(r"[,\s]+")
_BEZIER_WEIGHTS = tuple(
    ((1.0 - i / 32.0) ** 3, 3.0 * (1.0 - i / 32.0) ** 2 * (i / 32.0), 3.0 * (1.0 - i / 32.0) * (i / 32.0) ** 2, (i / 32.0) ** 3)
    for i in range(1, 33)
)
_BUILD_PACK_MOD = None


def _read_text_raw(path: Path | str) -> str:
    fd = os.open(path, os.O_RDONLY)
    try:
        chunk = os.read(fd, 65536)
        if len(chunk) < 65536:
            text = chunk.decode("utf-8")
        else:
            chunks = [chunk]
            while True:
                more = os.read(fd, 65536)
                if not more:
                    break
                chunks.append(more)
            text = b"".join(chunks).decode("utf-8")
    finally:
        os.close(fd)
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    return text


def strip_comments(text):
    return _COMMENT_RE.sub("", text) if "//" in text else text


def representations(text):
    """Splits an .icon file into {canvas: (tokens)}, one per CANVAS_DIMENSIONS block."""
    tokens = [t for t in _SPLIT_RE.split(strip_comments(text)) if t]
    reps, current, canvas = {}, None, None
    for token in tokens:
        if token == "CANVAS_DIMENSIONS":
            canvas = None
            current = []
            continue
        if canvas is None and current is not None and not token[0].isalpha():
            canvas = int(float(token.rstrip("f")))
            reps[canvas] = current
            continue
        if current is None:
            # No CANVAS_DIMENSIONS: Chrome's reference canvas, 48 dp (gfx::kReferenceSizeDip).
            current = []
            canvas = DEFAULT_CANVAS
            reps[canvas] = current
        current.append(token)
    return reps


def to_svg_paths(tokens):
    """Returns [(SVG path data, fill rule)] for one representation's tokens: one path per
    NEW_PATH, each filled even-odd unless it says FILL_RULE_NONZERO (as gfx::PaintVectorIcon)."""
    paths, out, rule, i = [], [], "evenodd", 0
    while i < len(tokens):
        name = tokens[i]
        i += 1
        if name == FILL_RULE:
            rule = "nonzero"
            continue
        if name in IGNORED:
            continue
        if name == NEW_PATH:
            if out:
                paths.append((" ".join(out), rule))
            out, rule = [], "evenodd"
            continue
        if name not in COMMANDS:
            raise ValueError(f"unsupported .icon command {name}")
        letter, arity = COMMANDS[name]
        args = [float(t.rstrip("f")) for t in tokens[i:i + arity]]
        if len(args) != arity:
            raise ValueError(f"{name} needs {arity} arguments")
        i += arity
        out.append(letter + (" " + " ".join(fmt(a) for a in args) if args else ""))
    if out:
        paths.append((" ".join(out), rule))
    return paths


def fmt(v):
    r = round(v, 4)
    if r == 0.0:
        return "0"
    s = f"{r:.4f}"
    if s[-1] == "0":
        s = s.rstrip("0")
        if s[-1] == ".":
            return s[:-1]
    return s


def svg(paths, canvas, fit=None):
    scale = GRID / canvas
    transform = f"scale({fmt(scale)})"
    if fit is not None:
        x0, y0, x1, y1 = ink_box(paths)
        k = fit / (max(x1 - x0, y1 - y0) * scale)
        s = scale * k
        tx = GRID / 2 - s * (x0 + x1) / 2
        ty = GRID / 2 - s * (y0 + y1) / 2
        transform = f"matrix({fmt(s)} 0 0 {fmt(s)} {fmt(tx)} {fmt(ty)})"
    body = "".join(f"<path fill-rule='{rule}' d='{d}'/>" for d, rule in paths)
    return (f"<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 {GRID} {GRID}'>"
            f"<g fill='currentColor' transform='{transform}'>{body}</g></svg>")


def _build_pack():
    global _BUILD_PACK_MOD
    if _BUILD_PACK_MOD is None:
        spec = importlib.util.spec_from_file_location("build_pack", Path(__file__).with_name("build_pack.py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _BUILD_PACK_MOD = module
    return _BUILD_PACK_MOD


def ink_box(paths):
    """The filled outline's bounds on the icon's own canvas: every segment's end points and its
    curves sampled, so a control point outside the ink does not count."""
    parse = _build_pack().parse_path
    min_x = min_y = float("inf")
    max_x = max_y = float("-inf")
    for d, _ in paths:
        cur = (0.0, 0.0)
        start = cur
        for seg in parse(d):
            kind = seg[0]
            if kind == "Z":
                cur = start
                continue
            if kind == "M":
                cur = start = seg[1]
                x, y = cur
                if x < min_x: min_x = x
                if x > max_x: max_x = x
                if y < min_y: min_y = y
                if y > max_y: max_y = y
                continue
            if kind == "C":
                (x0, y0), (x1, y1), (x2, y2), (x3, y3) = cur, seg[1], seg[2], seg[3]
                for w0, w1, w2, w3 in _BEZIER_WEIGHTS:
                    px = w0 * x0 + w1 * x1 + w2 * x2 + w3 * x3
                    py = w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3
                    if px < min_x: min_x = px
                    if px > max_x: max_x = px
                    if py < min_y: min_y = py
                    if py > max_y: max_y = py
            cur = seg[-1]
            x, y = cur
            if x < min_x: min_x = x
            if x > max_x: max_x = x
            if y < min_y: min_y = y
            if y > max_y: max_y = y
    return min_x, min_y, max_x, max_y


def build():
    manifest = json.loads(_read_text_raw(VENDOR / "manifest.json"))
    icons = []
    for entry in manifest["icons"]:
        source = VENDOR / "src" / entry["file"]
        reps = representations(_read_text_raw(source))
        canvas = entry["canvas"]
        if canvas not in reps:
            raise ValueError(f"{entry['file']} has no {canvas} dp representation (has {sorted(reps)})")
        fit = entry.get("fit")
        drawing = svg(to_svg_paths(reps[canvas]), canvas, fit)
        icon = {
            "name": entry["name"],
            "meaning": entry["meaning"],
            "line": drawing,
            "solid": drawing,
            "alts": [],
            "note": (f"Chromium {entry['file']} ({canvas} dp canvas, "
                     + (f"its ink fit to {fmt(fit)} of the {GRID} grid and centered), " if fit is not None
                        else f"scaled {fmt(GRID / canvas)} to the {GRID} grid), ")
                     +
                     f"revision {manifest['revision'][:12]}, BSD-3-Clause, The Chromium Authors. "
                     "Generated by scripts/icons/chromium_icons.py; do not edit."),
            "source": "chromium",
            "upstream": entry["file"],
            "sf": entry["sf"],
        }
        if entry.get("replaces"):
            icon["replaces"] = entry["replaces"]
        icons.append(icon)
    return json.dumps({"batch": "chromium", "icons": icons}, indent=1, ensure_ascii=False) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="fail when chromium.json is out of date")
    args = parser.parse_args()
    text = build()
    if args.check:
        if not OUTPUT.exists() or OUTPUT.read_text() != text:
            print("design/icons/source/chromium.json is out of date; run scripts/icons/chromium_icons.py", file=sys.stderr)
            return 1
        return 0
    OUTPUT.write_text(text)
    print(f"{len(json.loads(text)['icons'])} Chromium icons -> {OUTPUT.relative_to(REPO)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
