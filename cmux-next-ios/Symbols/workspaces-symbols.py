"""Writes the Workspaces tab's cmux glyphs as custom SF Symbols (static templates, Regular-M only).

    python3 cmux-next-ios/Symbols/workspaces-symbols.py [--preview DIR]

Each glyph has an outline and a `.fill` twin, the pair a tab bar swaps between unselected and selected, as
SF Symbols' own `x` / `x.fill`. They are drawn on buddy's 24-unit grid (`buddy-template.py`), 1.3 times its scale (below), so they have
the optical size of the SF Symbols beside them in the bar. Strokes are 1.25 units, about SF Regular's line weight at that size. One color (a
template): the bar tints them. `--preview DIR` also writes a plain SVG of each, for a quick look.

- `cmux.workspaces.stack`: two terminal windows, the front one with a prompt (`>_`): many workspaces.
- `cmux.workspaces.panes`: one window split in three panes, a prompt in the first: cmux's splits.
- `cmux.workspaces.sidebar`: a window with cmux's vertical tabs at its side and a block cursor.
"""
import math
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent
# SF Symbols' window glyphs (gearshape, square.stack.3d.up) reach past the cap height on both sides: drawn at
# buddy's cap-height scale these read about a quarter smaller than their neighbours in the bar (measured on
# iPhone 17 Pro, 2026-12-16), so they are 1.3 times that, centered on the cap height's middle.
S = 74 / 15 * 1.3  # grid unit -> template points
X0, CY = 1330.0, (1055.54 + 1126) / 2  # the glyph's left edge; the cap height's middle (grid y 12)
GX, GY = 2.0, 12.0
W = 1.25  # stroke: about 8 template points, SF Regular's line at this size
K = 0.5523  # cubic quarter-circle constant


def p(x, y):
    return f"{X0 + (x - GX) * S:.3f} {CY + (y - GY) * S:.3f}"


def rrect(x0, y0, x1, y1, r, cw=True):
    """A rounded rectangle, one radius or (top-left, top-right, bottom-right, bottom-left); cw on screen."""
    tl, tr, br, bl = r if isinstance(r, tuple) else (r, r, r, r)
    # Clockwise: top edge left to right, right edge down, bottom right to left, left edge up.
    seg = [
        ("L", (x1 - tr, y0)), ("C", (x1 - tr + tr * K, y0), (x1, y0 + tr - tr * K), (x1, y0 + tr)),
        ("L", (x1, y1 - br)), ("C", (x1, y1 - br + br * K), (x1 - br + br * K, y1), (x1 - br, y1)),
        ("L", (x0 + bl, y1)), ("C", (x0 + bl - bl * K, y1), (x0, y1 - bl + bl * K), (x0, y1 - bl)),
        ("L", (x0, y0 + tl)), ("C", (x0, y0 + tl - tl * K), (x0 + tl - tl * K, y0), (x0 + tl, y0)),
    ]
    start = (x0 + tl, y0)
    if cw:
        return f"M {p(*start)} " + " ".join(cmd(s) for s in seg) + " Z"
    # The same outline walked back: each segment from its end to the one before's.
    ends = [s[-1] for s in seg]
    out = [f"M {p(*start)}"]
    for i in range(len(seg) - 1, -1, -1):
        to = ends[i - 1] if i > 0 else start
        out.append(f"L {p(*to)}" if seg[i][0] == "L" else f"C {p(*seg[i][2])} {p(*seg[i][1])} {p(*to)}")
    return " ".join(out) + " Z"


def cmd(s):
    return f"L {p(*s[1])}" if s[0] == "L" else f"C {p(*s[1])} {p(*s[2])} {p(*s[3])}"


def ring(x0, y0, x1, y1, r):
    """A window outline: the rounded rectangle less its inside, one stroke wide."""
    return rrect(x0, y0, x1, y1, r) + " " + rrect(x0 + W, y0 + W, x1 - W, y1 - W, max(r - W, 0.01), cw=False)


def polygon(points, cw=True):
    pts = points if cw == (area(points) > 0) else list(reversed(points))
    return "M " + " L ".join(p(*q) for q in pts) + " Z"


def area(points):
    # Screen coordinates (y down): positive is clockwise on screen.
    return sum(a[0] * b[1] - b[0] * a[1] for a, b in zip(points, points[1:] + points[:1])) / 2


def chevron(x, y, h, w=W, cw=True):
    """A `>` whose left ends are at x, from y to y + h, with mitered tip and square ends."""
    half = h / 2
    tip = (x + half * 0.95, y + half)
    a, b = (x, y), (x, y + h)
    # Offsets perpendicular to each arm by half the stroke.
    def off(p0, p1, d):
        dx, dy = p1[0] - p0[0], p1[1] - p0[1]
        n = math.hypot(dx, dy)
        return (-dy / n * d, dx / n * d)
    o1 = off(a, tip, w / 2)
    o2 = off(tip, b, w / 2)
    # The tip's outer and inner miter points.
    ang = math.atan2(tip[1] - a[1], tip[0] - a[0])
    miter = (w / 2) / math.cos(ang)
    outer, inner = (tip[0] + miter, tip[1]), (tip[0] - miter, tip[1])
    pts = [(a[0] - o1[0], a[1] - o1[1]), outer, (b[0] - o2[0], b[1] - o2[1]),
           (b[0] + o2[0], b[1] + o2[1]), inner, (a[0] + o1[0], a[1] + o1[1])]
    return polygon(pts, cw)


def stack(fill):
    # The back window: only what shows above and right of the front one, a gap of G around it.
    bx0, by0, bx1, by1, r, G = 7.0, 4.5, 22.0, 15.0, 3.0, 1.3
    fx0, fy0, fx1, fy1 = 2.0, 8.5, 17.5, 19.5
    ri = r - W
    cut_y, cut_x = fy0 - G, fx1 + G
    back = " ".join([
        f"M {p(bx0, cut_y)} L {p(bx0, by0 + r)}",
        f"C {p(bx0, by0 + r - r * K)} {p(bx0 + r - r * K, by0)} {p(bx0 + r, by0)}",
        f"L {p(bx1 - r, by0)} C {p(bx1 - r + r * K, by0)} {p(bx1, by0 + r - r * K)} {p(bx1, by0 + r)}",
        f"L {p(bx1, by1 - r)} C {p(bx1, by1 - r + r * K)} {p(bx1 - r + r * K, by1)} {p(bx1 - r, by1)}",
        f"L {p(cut_x, by1)} L {p(cut_x, by1 - W)} L {p(bx1 - r, by1 - W)}",
        f"C {p(bx1 - r + ri * K, by1 - W)} {p(bx1 - W, by1 - r + ri * K)} {p(bx1 - W, by1 - r)}",
        f"L {p(bx1 - W, by0 + r)} C {p(bx1 - W, by0 + r - ri * K)} {p(bx1 - r + ri * K, by0 + W)} {p(bx1 - r, by0 + W)}",
        f"L {p(bx0 + r, by0 + W)} C {p(bx0 + r - ri * K, by0 + W)} {p(bx0 + W, by0 + r - ri * K)} {p(bx0 + W, by0 + r)}",
        f"L {p(bx0 + W, cut_y)} Z",
    ])
    prompt = [chevron(5.0, 11.7, 4.6, cw=not fill), rrect(10.2, 15.2, 14.4, 15.2 + W, 0.5, cw=not fill)]
    front = [rrect(fx0, fy0, fx1, fy1, r)] if fill else [ring(fx0, fy0, fx1, fy1, r)]
    return " ".join([back] + front + prompt)


def panes(fill):
    x0, y0, x1, y1, r = 2.0, 4.5, 22.0, 19.5, 3.2
    split_x, split_y = 11.4, 12.0
    if fill:
        g = 1.25  # the gap between panes
        left = rrect(x0, y0, split_x - g / 2, y1, (r, 0.8, 0.8, r))
        top = rrect(split_x + g / 2, y0, x1, split_y - g / 2, (0.8, r, 0.8, 0.8))
        bottom = rrect(split_x + g / 2, split_y + g / 2, x1, y1, (0.8, 0.8, r, 0.8))
        return " ".join([left, top, bottom, chevron(4.6, 9.7, 4.6, cw=False)])
    dividers = [rrect(split_x - W / 2, y0 + W / 2, split_x + W / 2, y1 - W / 2, 0.01),
                rrect(split_x, split_y - W / 2, x1 - W / 2, split_y + W / 2, 0.01)]
    return " ".join([ring(x0, y0, x1, y1, r)] + dividers + [chevron(4.6, 9.7, 4.6)])


def sidebar(fill):
    x0, y0, x1, y1, r = 2.0, 4.5, 22.0, 19.5, 3.2
    rail = 9.0  # the sidebar's right edge
    rows = [(8.0, True), (10.9, False), (13.8, False)]
    if fill:
        g = 1.25
        side = rrect(x0, y0, rail - g / 2, y1, (r, 0.8, 0.8, r))
        main = rrect(rail + g / 2, y0, x1, y1, (0.8, r, r, 0.8))
        holes = [rrect(3.9, y, 7.1 if first else 6.4, y + 1.35, 0.6, cw=False) for y, first in rows]
        cursor = rrect(13.4, 9.3, 16.2, 14.7, 0.9, cw=False)
        return " ".join([side, main] + holes + [cursor])
    divider = rrect(rail - W / 2, y0 + W / 2, rail + W / 2, y1 - W / 2, 0.01)
    bars = [rrect(4.3, y, 7.0 if first else 6.3, y + 1.35, 0.6) for y, first in rows]
    cursor = rrect(13.4, 9.3, 16.2, 14.7, 0.9)
    return " ".join([ring(x0, y0, x1, y1, r), divider] + bars + [cursor])


GLYPHS = {
    "cmux.workspaces.stack": stack,
    "cmux.workspaces.panes": panes,
    "cmux.workspaces.sidebar": sidebar,
}

LINE = 'style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;"'
TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<!--{name}: the Workspaces tab's glyph, from cmux-next-ios/Symbols/workspaces-symbols.py; do not edit-->
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
 <g id="Notes">
  <rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
  <text style="stroke:none;fill:black;font-family:sans-serif;font-size:13;font-weight:bold;" transform="matrix(1 0 0 1 263 322)">Weight/Scale Variations</text>
  <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.3.0</text>
 </g>
 <g id="Guides">
  <line id="Baseline-S" {line} x1="263" x2="3036" y1="696" y2="696"/>
  <line id="Capline-S" {line} x1="263" x2="3036" y1="625.541" y2="625.541"/>
  <line id="Baseline-M" {line} x1="263" x2="3036" y1="1126" y2="1126"/>
  <line id="Capline-M" {line} x1="263" x2="3036" y1="1055.54" y2="1055.54"/>
  <line id="Baseline-L" {line} x1="263" x2="3036" y1="1556" y2="1556"/>
  <line id="Capline-L" {line} x1="263" x2="3036" y1="1485.54" y2="1485.54"/>
  <line id="left-margin-Regular-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{left:.3f}" x2="{left:.3f}" y1="1030.79" y2="1150.12"/>
  <line id="right-margin-Regular-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{right:.3f}" x2="{right:.3f}" y1="1030.79" y2="1150.12"/>
 </g>
 <g id="Symbols">
  <g id="Regular-M">
   <path d="{d}"/>
  </g>
 </g>
</svg>
"""

CONTENTS = """{{
  "info" : {{
    "author" : "xcode",
    "version" : 1
  }},
  "symbols" : [
    {{
      "filename" : "{name}.svg",
      "idiom" : "universal"
    }}
  ]
}}
"""


def main(argv):
    preview = pathlib.Path(argv[argv.index("--preview") + 1]) if "--preview" in argv else None
    left, right = X0 - 6, X0 + 20 * S + 6
    for base, draw in GLYPHS.items():
        for fill in (False, True):
            name = base + (".fill" if fill else "")
            d = draw(fill)
            folder = ROOT / "Symbols.xcassets" / f"{name}.symbolset"
            folder.mkdir(parents=True, exist_ok=True)
            (folder / f"{name}.svg").write_text(TEMPLATE.format(name=name, line=LINE, left=left, right=right, d=d))
            (folder / "Contents.json").write_text(CONTENTS.format(name=name))
            if preview:
                preview.mkdir(parents=True, exist_ok=True)
                (preview / f"{name}.svg").write_text(
                    f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{left - 10:.1f} 1030 {right - left + 20:.1f} 125" '
                    f'width="{4 * (right - left + 20):.0f}" height="400"><rect width="9999" height="9999" x="0" y="0" fill="white"/>'
                    f'<path d="{d}" fill="black" fill-rule="nonzero"/></svg>')
            print(folder.relative_to(ROOT.parent.parent))


if __name__ == "__main__":
    main(sys.argv)
