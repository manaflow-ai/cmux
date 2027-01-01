#!/usr/bin/env python3
"""Builds the cmux icon pack from the authored SVGs in design/icons/source/.

Each authored icon has a Line, a Solid and optionally a Cat drawing, written as plain SVG on a 24-unit
grid (design/icons/SPEC.md). Native (CmuxNextIcons) and web (the agent pane) draw the same flattened
form, so neither needs an SVG engine:

    {"id": "cmux", "version": 1, "grid": 24,
     "icons": {"agent.chat": {"line": [layer...], "solid": [layer...], "cat": [layer...]}}}

A layer is {"d": path, "op": op} plus optional fields:
- d uses only absolute M, L, C and Z. Arcs, quadratics, rects, circles and ellipses become cubics, and
  every transform is applied.
- op is "stroke", "fill", "clearFill" or "clearStroke". Clear ops erase what earlier layers drew (an SVG
  mask's black shapes); masks are always the first drawn content, so a flat list is exact.
- w: stroke width (stroke ops). Caps and joins are round unless "cap" or "join" says otherwise.
- alpha: 0-1 opacity. dash and dashPhase: dash pattern in grid units (pathLength already resolved).
- accent: true for Cat-accent layers, drawn in the accent color.
- rule: "evenodd" for fills drawn with the even-odd rule (SVG fill-rule); nonzero otherwise.

A source icon may also give "sf" (its SF Symbol fallback; it stands for that symbol only when
"replaces" lists it), "source" (provenance, "chromium" for scripts/icons/chromium_icons.py's batch) and
"overrides" (SF Symbols the app draws as this icon even where it otherwise draws system symbols: toolbars,
the palette, menus and the pages' symbol images).

Also writes the catalog (name, meaning, SF Symbol fallback, dense style, family) and the generated Swift
IconName members. Run with --check to verify the outputs are up to date.
"""
import argparse
import json
import math
import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SOURCE = REPO / "design" / "icons" / "source"
# An alternate family laid over the pack by Debug Settings `icons.family` (custom: Lucas 2026-10-17).
SOURCE_CUSTOM = REPO / "design" / "icons" / "source-custom"
NATIVE = REPO / "Packages" / "macOS" / "CmuxNext" / "Sources" / "CmuxNextIcons"
WEB = REPO / "webviews" / "src" / "agent-session" / "acpmux" / "icons"
OUTPUTS = {
    "pack_native": NATIVE / "Resources" / "cmux-icons.json",
    "catalog_native": NATIVE / "Resources" / "icon-catalog.json",
    "names_swift": NATIVE / "IconName+Members.swift",
    "catalog_swift": NATIVE / "IconName+Catalog.swift",
    "pack_web": WEB / "cmuxIcons.json",
    "catalog_web": WEB / "iconCatalog.json",
    "pack_custom_native": NATIVE / "Resources" / "cmux-icons-custom.json",
    "pack_custom_web": WEB / "cmuxIconsCustom.json",
    "pack_neko_web": WEB / "nekoCandidate.json",
    "pack_neko_rounds_web": WEB / "nekoRounds.json",
}
# Neko is deliberately conservative. The icon spec allows a cat cue only when it is natural;
# repeated ears are a candidate to evaluate, not evidence of a finished semantic icon family.
# These two action drawings are the only generated fill-ins in this round, both on a frame/top edge
# for gallery evaluation only. These drawings have NOT passed the quality bar.
# Status, error, destructive and security marks stay unchanged.
NEKO_FILL_INS = {
    "action.copy": "M5.5 4.5V2.25L7.5 4M13.5 4.5V2.25L11.5 4",
    "action.pin": "M9 3.5V1.5L11 3.5M15 3.5V1.5L13 3.5",
}
# Neko art-round experiments, drawn by the gallery through the shared renderer (currentColor, the
# pack's stroke normalization) instead of as <img> files. Each direction is an overlay of the drawings
# it changes; its SVGs stay in design/icons/neko-candidates/. Round 2 names files NN-dir-action.svg,
# round 3 names them <direction>/<icon name>.svg.
NEKO_CANDIDATES = REPO / "design" / "icons" / "neko-candidates"
NEKO_ROUND2_ACTIONS = {"copy": "action.copy", "retry": "action.retry", "speak": "media.audio"}
NEKO_ROUNDS = {
    "earfold": ("round2", "01-earfold-"),
    "tailterm": ("round2", "02-tailterm-"),
    "whisker": ("round2", "03-whisker-"),
    "r3tail": ("round3", "tail/"),
    "r3mix": ("round3", "mix/"),
    # One cat mark (app.cmux) instead of a family: neko-candidates/mark/README.md.
    "markhead": ("mark", "head/"),
    "marktile": ("mark", "tile/"),
    "marktail": ("mark", "tail/"),
}
# Existing Cat accents include two drawings that are valid for the general Cat accent but violate
# the Neko family contract: status marks and security/privacy marks stay semantic and unadorned.
NEKO_EXCLUDED = {"state.idle", "browser.incognito"}
NUM = re.compile(r"-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?")
_TRANSFORM_RE = re.compile(r"(\w+)\s*\(([^)]*)\)")
_MASK_REF_RE = re.compile(r"url\(#([^)]+)\)")
_SF_RE = re.compile(r"[a-z0-9]+(?:\.[a-z0-9]+)*")
_MEMBER_SPLIT_RE = re.compile(r"[.\-_]")
_COLOR_MAP = {
    "": None,
    "none": None,
    "transparent": None,
    "#000": "black",
    "#000000": "black",
    "black": "black",
    "#fff": "white",
    "#ffffff": "white",
    "white": "white",
    "currentcolor": "ink",
}
_BEZIER_WEIGHTS = tuple(
    ((1.0 - k / 32.0) ** 3, 3.0 * (1.0 - k / 32.0) ** 2 * (k / 32.0), 3.0 * (1.0 - k / 32.0) * (k / 32.0) ** 2, (k / 32.0) ** 3)
    for k in range(1, 33)
)
ARITY = {"M": 2, "L": 2, "H": 1, "V": 1, "C": 6, "S": 4, "Q": 4, "T": 2, "A": 7, "Z": 0}
DENSE_SOLID = re.compile(r"^(status|state|task\.status)\.|\.dot$")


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


def _scan_sorted(directory: Path, suffix: str, prefix: str = "") -> list[Path]:
    try:
        it = os.scandir(directory)
    except OSError:
        return []
    names: list[str] = []
    with it:
        for entry in it:
            n = entry.name
            if n.endswith(suffix) and (not prefix or n.startswith(prefix)):
                names.append(n)
    names.sort()
    return [directory / n for n in names]


def fmt(v):
    r = round(v, 3)
    if r == 0.0:
        return "0"
    s = f"{r:.3f}"
    if s[-1] == "0":
        s = s.rstrip("0")
        if s[-1] == ".":
            return s[:-1]
    return s


# MARK: Affine transforms, as (a, b, c, d, e, f) like SVG matrix().

IDENTITY = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)


def multiply(m, n):
    if m == IDENTITY:
        return n
    if n == IDENTITY:
        return m
    a, b, c, d, e, f = m
    a2, b2, c2, d2, e2, f2 = n
    return (a * a2 + c * b2, b * a2 + d * b2, a * c2 + c * d2, b * c2 + d * d2, a * e2 + c * f2 + e, b * e2 + d * f2 + f)


def parse_transform(text):
    if not text:
        return IDENTITY
    m = IDENTITY
    for name, args in _TRANSFORM_RE.findall(text):
        v = [float(x) for x in NUM.findall(args)]
        if name == "matrix":
            t = tuple(v)
        elif name == "translate":
            t = (1, 0, 0, 1, v[0], v[1] if len(v) > 1 else 0)
        elif name == "scale":
            t = (v[0], 0, 0, v[1] if len(v) > 1 else v[0], 0, 0)
        elif name == "rotate":
            r = math.radians(v[0])
            t = (math.cos(r), math.sin(r), -math.sin(r), math.cos(r), 0, 0)
            if len(v) == 3:
                t = multiply(multiply((1, 0, 0, 1, v[1], v[2]), t), (1, 0, 0, 1, -v[1], -v[2]))
        else:
            raise ValueError(f"unsupported transform {name}")
        m = multiply(m, t)
    return m


def apply(m, x, y):
    a, b, c, d, e, f = m
    return a * x + c * y + e, b * x + d * y + f


def scale_of(m):
    return math.sqrt(abs(m[0] * m[3] - m[1] * m[2]))


# MARK: Paths as segment lists: ("M", p) ("L", p) ("C", p1, p2, p) ("Z",)


def tokens(d):
    """Tokenizes path data; arc flags may be packed ('a1 1 0 011.5 2')."""
    out = []
    append = out.append
    num_match = NUM.match
    pos = 0
    n = len(d)
    is_arc = False
    argn = 0
    while pos < n:
        ch = d[pos]
        if ch in " ,\t\n\r":
            pos += 1
        elif ch.isalpha():
            is_arc = ch in ("A", "a")
            argn = 0
            append(ch)
            pos += 1
        elif is_arc and argn % 7 in (3, 4) and ch in "01":
            append(0.0 if ch == "0" else 1.0)
            pos += 1
            argn += 1
        else:
            m = num_match(d, pos)
            if not m:
                raise ValueError(f"bad path data at {pos}: {d!r}")
            append(float(m.group()))
            pos = m.end()
            argn += 1
    return out


def arc_to_cubics(x1, y1, rx, ry, phi, large, sweep, x2, y2):
    """SVG arc to cubic Beziers (SVG implementation notes, F.6.5)."""
    if rx == 0 or ry == 0 or (x1 == x2 and y1 == y2):
        return [("L", (x2, y2))]
    rx, ry = abs(rx), abs(ry)
    phi = math.radians(phi)
    cp, sp = math.cos(phi), math.sin(phi)
    dx, dy = (x1 - x2) / 2, (y1 - y2) / 2
    x1p, y1p = cp * dx + sp * dy, -sp * dx + cp * dy
    lam = (x1p / rx) ** 2 + (y1p / ry) ** 2
    if lam > 1:
        rx, ry = rx * math.sqrt(lam), ry * math.sqrt(lam)
    num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
    den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
    coef = math.sqrt(max(0.0, num / den)) * (-1 if large == sweep else 1)
    cxp, cyp = coef * rx * y1p / ry, -coef * ry * x1p / rx
    cx, cy = cp * cxp - sp * cyp + (x1 + x2) / 2, sp * cxp + cp * cyp + (y1 + y2) / 2

    def angle(ux, uy, vx, vy):
        a = math.atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        return a

    t1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    dt = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
    if not sweep and dt > 0:
        dt -= 2 * math.pi
    elif sweep and dt < 0:
        dt += 2 * math.pi
    n = max(1, math.ceil(abs(dt) / (math.pi / 2) - 1e-9))
    step = dt / n
    k = 4 / 3 * math.tan(step / 4)
    segs = []

    def point(t):
        x, y = rx * math.cos(t), ry * math.sin(t)
        return cp * x - sp * y + cx, sp * x + cp * y + cy

    def deriv(t):
        x, y = -rx * math.sin(t), ry * math.cos(t)
        return cp * x - sp * y, sp * x + cp * y

    t = t1
    for _ in range(n):
        p0, p3 = point(t), point(t + step)
        d0, d3 = deriv(t), deriv(t + step)
        segs.append(("C", (p0[0] + k * d0[0], p0[1] + k * d0[1]), (p3[0] - k * d3[0], p3[1] - k * d3[1]), p3))
        t += step
    segs[-1] = ("C", segs[-1][1], segs[-1][2], (x2, y2))
    return segs


def parse_path(d):
    toks, i, cmd = tokens(d), 0, None
    segs, cur, start, last_c, last_q = [], (0.0, 0.0), (0.0, 0.0), None, None
    while i < len(toks):
        if isinstance(toks[i], str):
            cmd = toks[i]
            i += 1
            if cmd.upper() == "Z":
                segs.append(("Z",))
                cur, last_c, last_q = start, None, None
                continue
        if cmd is None or cmd.upper() == "Z":
            raise ValueError(f"path data has a number without a command: {d!r}")
        n = ARITY[cmd.upper()]
        a = toks[i:i + n]
        i += n
        rel, up = cmd.islower(), cmd.upper()
        ox, oy = cur if rel else (0.0, 0.0)
        if up == "M":
            cur = start = (a[0] + ox, a[1] + oy)
            segs.append(("M", cur))
            cmd = "l" if rel else "L"   # implicit lineto after moveto
            last_c = last_q = None
            continue
        if up == "L":
            p = (a[0] + ox, a[1] + oy)
            segs.append(("L", p))
            last_c = last_q = None
        elif up == "H":
            p = (a[0] + ox if rel else a[0], cur[1])
            segs.append(("L", p))
            last_c = last_q = None
        elif up == "V":
            p = (cur[0], a[0] + oy if rel else a[0])
            segs.append(("L", p))
            last_c = last_q = None
        elif up == "C":
            c1, c2, p = (a[0] + ox, a[1] + oy), (a[2] + ox, a[3] + oy), (a[4] + ox, a[5] + oy)
            segs.append(("C", c1, c2, p))
            last_c, last_q = c2, None
        elif up == "S":
            c1 = (2 * cur[0] - last_c[0], 2 * cur[1] - last_c[1]) if last_c else cur
            c2, p = (a[0] + ox, a[1] + oy), (a[2] + ox, a[3] + oy)
            segs.append(("C", c1, c2, p))
            last_c, last_q = c2, None
        elif up in ("Q", "T"):
            if up == "Q":
                q, p = (a[0] + ox, a[1] + oy), (a[2] + ox, a[3] + oy)
            else:
                q = (2 * cur[0] - last_q[0], 2 * cur[1] - last_q[1]) if last_q else cur
                p = (a[0] + ox, a[1] + oy)
            c1 = (cur[0] + 2 / 3 * (q[0] - cur[0]), cur[1] + 2 / 3 * (q[1] - cur[1]))
            c2 = (p[0] + 2 / 3 * (q[0] - p[0]), p[1] + 2 / 3 * (q[1] - p[1]))
            segs.append(("C", c1, c2, p))
            last_c, last_q = None, q
        elif up == "A":
            p = (a[5] + ox, a[6] + oy)
            segs += arc_to_cubics(cur[0], cur[1], a[0], a[1], a[2], int(a[3]), int(a[4]), p[0], p[1])
            last_c = last_q = None
        cur = p
    return segs


def ellipse(cx, cy, rx, ry):
    return ([("M", (cx + rx, cy))] + arc_to_cubics(cx + rx, cy, rx, ry, 0, 0, 1, cx - rx, cy)
            + arc_to_cubics(cx - rx, cy, rx, ry, 0, 0, 1, cx + rx, cy) + [("Z",)])


def rect(x, y, w, h, rx, ry):
    rx, ry = min(rx, w / 2), min(ry, h / 2)
    if rx <= 0 or ry <= 0:
        return [("M", (x, y)), ("L", (x + w, y)), ("L", (x + w, y + h)), ("L", (x, y + h)), ("Z",)]
    segs = [("M", (x + rx, y)), ("L", (x + w - rx, y))]
    segs += arc_to_cubics(x + w - rx, y, rx, ry, 0, 0, 1, x + w, y + ry)
    segs.append(("L", (x + w, y + h - ry)))
    segs += arc_to_cubics(x + w, y + h - ry, rx, ry, 0, 0, 1, x + w - rx, y + h)
    segs.append(("L", (x + rx, y + h)))
    segs += arc_to_cubics(x + rx, y + h, rx, ry, 0, 0, 1, x, y + h - ry)
    segs.append(("L", (x, y + ry)))
    segs += arc_to_cubics(x, y + ry, rx, ry, 0, 0, 1, x + rx, y)
    segs.append(("Z",))
    return segs


def transformed(segs, m):
    if m == IDENTITY:
        return segs
    a, b, c, d, e, f = m
    out = []
    append = out.append
    for s in segs:
        kind = s[0]
        if kind == "Z":
            append(s)
        elif kind == "C":
            p1, p2, p3 = s[1], s[2], s[3]
            append((
                "C",
                (a * p1[0] + c * p1[1] + e, b * p1[0] + d * p1[1] + f),
                (a * p2[0] + c * p2[1] + e, b * p2[0] + d * p2[1] + f),
                (a * p3[0] + c * p3[1] + e, b * p3[0] + d * p3[1] + f),
            ))
        else:
            p1 = s[1]
            append((kind, (a * p1[0] + c * p1[1] + e, b * p1[0] + d * p1[1] + f)))
    return out


def length(segs):
    total, cur, start = 0.0, (0.0, 0.0), (0.0, 0.0)
    hypot = math.hypot
    for s in segs:
        kind = s[0]
        if kind == "M":
            cur = start = s[1]
        elif kind == "L":
            p = s[1]
            total += hypot(p[0] - cur[0], p[1] - cur[1])
            cur = p
        elif kind == "C":
            x0, y0 = cur
            x1, y1 = s[1]
            x2, y2 = s[2]
            x3, y3 = s[3]
            px, py = x0, y0
            for w0, w1, w2, w3 in _BEZIER_WEIGHTS:
                nx = w0 * x0 + w1 * x1 + w2 * x2 + w3 * x3
                ny = w0 * y0 + w1 * y1 + w2 * y2 + w3 * y3
                total += hypot(nx - px, ny - py)
                px, py = nx, ny
            cur = s[3]
        elif kind == "Z":
            total += hypot(start[0] - cur[0], start[1] - cur[1])
            cur = start
    return total


def serialize(segs):
    parts = []
    append = parts.append
    f = fmt
    for s in segs:
        kind = s[0]
        if kind == "Z":
            append("Z")
        elif kind == "C":
            p1, p2, p3 = s[1], s[2], s[3]
            append(f"C{f(p1[0])} {f(p1[1])} {f(p2[0])} {f(p2[1])} {f(p3[0])} {f(p3[1])}")
        else:
            p1 = s[1]
            append(f"{kind}{f(p1[0])} {f(p1[1])}")
    return "".join(parts)


# MARK: SVG tree to layers

INHERITED = ("fill", "fill-rule", "stroke", "stroke-width", "stroke-linecap", "stroke-linejoin", "class")


def color_kind(value):
    if not value:
        return None
    v = value.strip().lower()
    if v in _COLOR_MAP:
        return _COLOR_MAP[v]
    if "accent" in v:
        return "accent"
    return "ink"


def geometry(el, tag):
    a = el.attrib
    g = lambda k, d=0.0: float(a.get(k, d))
    if tag == "path":
        return parse_path(a["d"])
    if tag == "circle":
        return ellipse(g("cx"), g("cy"), g("r"), g("r"))
    if tag == "ellipse":
        return ellipse(g("cx"), g("cy"), g("rx"), g("ry"))
    if tag == "rect":
        rx = a.get("rx", a.get("ry", "0"))
        ry = a.get("ry", rx)
        return rect(g("x"), g("y"), g("width"), g("height"), float(rx), float(ry))
    if tag == "line":
        return [("M", (g("x1"), g("y1"))), ("L", (g("x2"), g("y2")))]
    raise ValueError(f"unsupported element <{tag}>")


def inherit(style, el):
    attrib = el.attrib
    copied = False
    for k in INHERITED:
        if k in attrib:
            if not copied:
                style = dict(style)
                copied = True
            style[k] = attrib[k]
    return style


def walk(el, style, m, masks, out, root_style, in_mask=False):
    raw_tag = el.tag
    tag = raw_tag[raw_tag.rfind("}") + 1:] if "}" in raw_tag else raw_tag
    if tag in ("defs", "mask", "title", "desc"):
        return
    attrib = el.attrib
    if attrib:
        style = inherit(style, el)
        for k in ("opacity", "fill-opacity", "stroke-opacity"):
            if k in attrib:
                if style is root_style:
                    style = dict(style)
                style = dict(style)
                style[k] = float(style.get(k, 1.0)) * float(attrib[k])
        tr = attrib.get("transform")
        if tr:
            m = multiply(m, parse_transform(tr))
        mask_attr = attrib.get("mask")
        mask_ref = _MASK_REF_RE.match(mask_attr) if mask_attr else None
    else:
        mask_ref = None
    if mask_ref and (out or in_mask):
        # A clear layer erases everything drawn before it, so a masked element must come first.
        raise ValueError("a masked element must be the first drawn content")
    if tag in ("svg", "g"):
        for child in el:
            walk(child, style, m, masks, out, root_style, in_mask)
    else:
        emit(el, tag, style, m, out, in_mask)
    if mask_ref:
        mask = masks[mask_ref.group(1)]
        # Mask content inherits from the mask's own ancestors (the root), in the user space of the
        # element that references it.
        base = inherit(root_style, mask)
        for child in mask:
            walk(child, base, m, masks, out, root_style, in_mask=True)


def emit(el, tag, style, m, out, in_mask):
    segs = transformed(geometry(el, tag), m)
    d = serialize(segs)
    accent = "accent" in style.get("class", "")
    fill, stroke = color_kind(style.get("fill", "black")), color_kind(style.get("stroke"))
    if not in_mask and "white" in (fill, stroke):
        raise ValueError("white paint outside a mask would draw as ink")
    width = float(style.get("stroke-width", 1)) * scale_of(m)
    common = {}
    if not in_mask:
        alpha = float(style.get("opacity", 1.0))
        if alpha < 1:
            common["alpha"] = round(alpha, 3)
    if accent or fill == "accent" or stroke == "accent":
        common["accent"] = True
    if fill and not (in_mask and fill == "white"):
        layer = {"d": d, "op": "clearFill" if in_mask else "fill", **common}
        if style.get("fill-rule") == "evenodd":
            layer["rule"] = "evenodd"
        a = float(style.get("fill-opacity", 1.0))
        if a < 1 and not in_mask:
            layer["alpha"] = round(a * layer.get("alpha", 1.0), 3)
        out.append(layer)
    if stroke and not (in_mask and stroke == "white"):
        layer = {"d": d, "op": "clearStroke" if in_mask else "stroke", "w": round(width, 3), **common}
        a = float(style.get("stroke-opacity", 1.0))
        if a < 1 and not in_mask:
            layer["alpha"] = round(a * layer.get("alpha", 1.0), 3)
        cap, join = style.get("stroke-linecap", "butt"), style.get("stroke-linejoin", "miter")
        if cap != "round":
            layer["cap"] = cap
        if join != "round":
            layer["join"] = join
        dash = el.attrib.get("stroke-dasharray")
        if dash and dash != "none":
            values = [float(v) for v in NUM.findall(dash)]
            factor = scale_of(m)
            if "pathLength" in el.attrib:
                factor = length(segs) / float(el.attrib["pathLength"])
            layer["dash"] = [round(v * factor, 3) for v in values]
            # pathLength scales the offset too (SVG 2). Lengths are exact here; Chrome's differ by a
            # few percent on rounded rects, so its dashes drift around the frame.
            phase = float(el.attrib.get("stroke-dashoffset", 0)) * factor
            if phase:
                layer["dashPhase"] = round(phase, 3)
        out.append(layer)


def layers(svg):
    root = ET.fromstring(svg)
    masks = {}
    if "<mask" in svg:
        for el in root.iter():
            t = el.tag
            if t == "mask" or t.endswith("}mask"):
                masks[el.attrib["id"]] = el
    out = []
    # SVG defaults: fill black, no stroke. Root attributes override through walk().
    base_style = {"fill": "black"}
    walk(root, base_style, IDENTITY, masks, out, inherit(base_style, root))
    return out


# MARK: Catalog


def sf_fallback(icon):
    if icon.get("sf"):
        return icon["sf"]
    for value in icon.get("replaces") or []:
        if _SF_RE.fullmatch(value):
            return value
    return "questionmark.square.dashed"


_SWIFT_KEYWORDS = frozenset(("default", "repeat", "return", "import", "extension", "protocol", "case"))


def swift_member(name):
    parts = _MEMBER_SPLIT_RE.split(name)
    member = parts[0] + "".join(p[:1].upper() + p[1:] for p in parts[1:])
    return f"`{member}`" if member in _SWIFT_KEYWORDS else member


def build():
    icons, catalog = {}, []
    neko_fill_in_sources = {}
    for path in _scan_sorted(SOURCE, ".json"):
        for icon in json.loads(_read_text_raw(path))["icons"]:
            name = icon["name"]
            if name in icons:
                raise ValueError(f"duplicate icon {name}")
            drawing = {"line": layers(icon["line"]), "solid": layers(icon["solid"])}
            if icon.get("cat"):
                drawing["cat"] = layers(icon["cat"])
            elif name in NEKO_FILL_INS and name not in NEKO_EXCLUDED:
                neko_fill_in_sources[name] = (icon["line"], icon["solid"])
            icons[name] = drawing
            entry = {"name": name, "meaning": icon["meaning"], "sf": sf_fallback(icon), "family": name.rsplit(".", 1)[0]}
            if DENSE_SOLID.search(name):
                entry["denseStyle"] = "solid"
            if icon.get("source"):
                entry["source"] = icon["source"]
            # An icon whose fallback is not in `replaces` does not stand for that SF Symbol, so
            # `icon(symbol:)` keeps drawing the symbol's own icon (Chromium icons name a fallback
            # without claiming it app-wide).
            if icon.get("sf") and icon["sf"] not in (icon.get("replaces") or []):
                entry["alias"] = False
            if icon.get("overrides"):
                entry["overrides"] = icon["overrides"]
            catalog.append(entry)
    pack = {"id": "cmux", "version": 1, "grid": 24, "icons": dict(sorted(icons.items()))}
    catalog.sort(key=lambda e: e["name"])
    header = "// Generated by scripts/icons/build_pack.py from design/icons/source. Do not edit.\n\n"
    swift_names = [swift_member(e["name"]) for e in catalog]
    members = "\n".join(
        f"    nonisolated public static let {sm} = IconName(\"{e['name']}\")"
        for sm, e in zip(swift_names, catalog)
    )
    swift = header + "extension IconName {\n" + members + "\n}\n"
    catalog_swift = (header + "extension IconName {\n"
                     "    /// Every catalog name, in name order.\n"
                     "    nonisolated public static let catalog: [IconName] = [\n"
                     + "\n".join(f"        .{sm}," for sm in swift_names).rstrip(",") + "\n    ]\n}\n")
    pack_text = json.dumps(pack, separators=(",", ":"), ensure_ascii=False) + "\n"
    custom = {}
    for path in _scan_sorted(SOURCE_CUSTOM, ".json"):
        for icon in json.loads(_read_text_raw(path))["icons"]:
            if icon["name"] not in icons:
                raise ValueError(f"custom icon {icon['name']} is not in the pack")
            custom[icon["name"]] = {"line": layers(icon["line"]), "solid": layers(icon["solid"])}
    custom_text = json.dumps({"id": "cmux-custom", "version": 1, "grid": 24, "icons": dict(sorted(custom.items()))},
                             separators=(",", ":"), ensure_ascii=False) + "\n"
    # Reuse already-parsed cat/solid layers from the first pass (zero duplicate JSON reads or SVG parses).
    neko = {}
    for name, drawing in icons.items():
        if name in NEKO_EXCLUDED:
            continue
        if "cat" in drawing:
            neko[name] = {"line": drawing["cat"], "solid": drawing["solid"]}
        elif name in neko_fill_in_sources:
            ears = NEKO_FILL_INS[name]
            line_svg, solid_svg = neko_fill_in_sources[name]
            neko_svg = line_svg.replace("</svg>", f"<path class='accent' stroke='var(--accent)' d='{ears}'/></svg>")
            neko_solid_svg = solid_svg.replace("</svg>", f"<path class='accent' stroke='var(--accent)' d='{ears}'/></svg>")
            neko[name] = {"line": layers(neko_svg), "solid": layers(neko_solid_svg)}
    neko_text = json.dumps({"id": "cmux-neko", "version": 1, "grid": 24, "icons": dict(sorted(neko.items()))},
                           separators=(",", ":"), ensure_ascii=False) + "\n"
    rounds = {}
    for direction, (folder, prefix) in NEKO_ROUNDS.items():
        drawings = {}
        base_dir = NEKO_CANDIDATES / folder
        if "/" in prefix:
            sub, file_prefix = prefix.rsplit("/", 1)
            scan_dir = base_dir / sub
        else:
            scan_dir = base_dir
            file_prefix = prefix
        for path in _scan_sorted(scan_dir, ".svg", file_prefix):
            stem = path.name[len(file_prefix):-len(".svg")]
            name = NEKO_ROUND2_ACTIONS.get(stem, stem) if folder == "round2" else stem
            if name not in icons:
                raise ValueError(f"neko {direction}: {name} is not in the pack")
            line = layers(_read_text_raw(path))
            drawings[name] = {"line": line, "solid": line}
        if not drawings:
            raise ValueError(f"neko {direction}: no drawings under {folder}/{prefix}")
        rounds[direction] = {"id": f"cmux-neko-{direction}", "version": 1, "grid": 24,
                             "icons": dict(sorted(drawings.items()))}
    rounds_text = json.dumps(rounds, separators=(",", ":"), ensure_ascii=False) + "\n"
    return {
        "pack_native": pack_text,
        "pack_web": pack_text,
        "pack_custom_native": custom_text,
        "pack_custom_web": custom_text,
        "pack_neko_web": neko_text,
        "pack_neko_rounds_web": rounds_text,
        "catalog_native": json.dumps({"icons": catalog}, indent=1, ensure_ascii=False) + "\n",
        "catalog_web": json.dumps({"icons": catalog}, separators=(",", ":"), ensure_ascii=False) + "\n",
        "names_swift": swift,
        "catalog_swift": catalog_swift,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="fail when an output is out of date")
    args = parser.parse_args()
    outputs = build()
    stale = []
    for key, text in outputs.items():
        path = OUTPUTS[key]
        if args.check:
            try:
                existing = _read_text_raw(path)
            except OSError:
                existing = None
            if existing != text:
                stale.append(str(path.relative_to(REPO)))
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
    if stale:
        print("icon pack out of date; run scripts/icons/build_pack.py:\n  " + "\n  ".join(stale), file=sys.stderr)
        return 1
    if not args.check:
        print(f"{len(json.loads(outputs['pack_native'])['icons'])} icons -> " + ", ".join(str(p.relative_to(REPO)) for p in OUTPUTS.values()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
