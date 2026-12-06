"""Optical measures of an agent mark, for its padding (Lawrence 2026-12-05: "problem for a lot of them is not
enough padding; think from first principles").

A mark's ink is rasterized (scanline, even-odd or nonzero per path, strokes as thick polylines) on an N x N grid
over its view box. From the mask come: the ink's bounding box, its coverage (the fraction of the box's square that
is ink) and its centroid. Pure Python, no dependencies, so the generator computes padding once, in the catalog,
for every surface (Swift, the webviews, the mask chips).
"""
import math


def flatten(segments, steps=16):
    """Subpaths of absolute M/L/C/Z segments (generate.parse_path) as point lists."""
    out, cur, start = [], None, None
    for seg in segments:
        op, pts = seg[0], seg[1:]
        if op == "M":
            cur = start = pts[0]
            out.append([cur])
        elif op == "L":
            cur = pts[0]
            out[-1].append(cur)
        elif op == "C":
            (x0, y0), (x1, y1), (x2, y2), (x3, y3) = cur, *pts
            for i in range(1, steps + 1):
                s = i / steps
                u = 1 - s
                out[-1].append((u ** 3 * x0 + 3 * u * u * s * x1 + 3 * u * s * s * x2 + s ** 3 * x3,
                                u ** 3 * y0 + 3 * u * u * s * y1 + 3 * u * s * s * y2 + s ** 3 * y3))
            cur = pts[-1]
        elif op == "Z" and start is not None:
            out[-1].append(start)
            cur = start
    return [p for p in out if len(p) > 1]


def _fill(mask, polys, n, x0, y0, scale, even_odd):
    for row in range(n):
        y = y0 + (row + 0.5) / scale
        crossings = []
        for poly in polys:
            for (ax, ay), (bx, by) in zip(poly, poly[1:] + poly[:1]):
                if (ay <= y < by) or (by <= y < ay):
                    crossings.append((ax + (y - ay) * (bx - ax) / (by - ay), 1 if by > ay else -1))
        crossings.sort()
        winding = 0
        for i, (x, direction) in enumerate(crossings[:-1]):
            winding += direction
            inside = (winding % 2 != 0) if even_odd else winding != 0
            if not inside:
                continue
            a = max(0, int(math.ceil((x - x0) * scale - 0.5)))
            b = min(n, int(math.floor((crossings[i + 1][0] - x0) * scale - 0.5)) + 1)
            for col in range(a, b):
                mask[row][col] = 1


def _stroke(mask, polys, n, x0, y0, scale, width):
    r = width / 2 * scale
    for poly in polys:
        for (ax, ay), (bx, by) in zip(poly, poly[1:]):
            ax, ay, bx, by = (ax - x0) * scale, (ay - y0) * scale, (bx - x0) * scale, (by - y0) * scale
            for row in range(max(0, int(min(ay, by) - r)), min(n, int(max(ay, by) + r) + 1)):
                for col in range(max(0, int(min(ax, bx) - r)), min(n, int(max(ax, bx) + r) + 1)):
                    px, py = col + 0.5, row + 0.5
                    dx, dy = bx - ax, by - ay
                    t = 0 if dx == dy == 0 else max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)))
                    if (px - ax - t * dx) ** 2 + (py - ay - t * dy) ** 2 <= r * r:
                        mask[row][col] = 1


def measure(paths, view_box, parse_path, n=128):
    """{bbox: (x0, y0, x1, y1) in view-box units, coverage: ink / box square, centroid: (x, y)} of the drawn
    paths (mono-hidden ones skipped), rasterized on an n x n grid over the view box's square."""
    side = max(view_box[2], view_box[3])
    x0 = view_box[0] + (view_box[2] - side) / 2
    y0 = view_box[1] + (view_box[3] - side) / 2
    scale = n / side
    mask = [[0] * n for _ in range(n)]
    for item in paths:
        if item.get("monoOpacity") == 0:
            continue
        layer = [[0] * n for _ in range(n)]
        polys = flatten(parse_path(item["d"]))
        if item.get("strokeWidth"):
            _stroke(layer, polys, n, x0, y0, scale, item["strokeWidth"])
        else:
            _fill(layer, polys, n, x0, y0, scale, item.get("evenOdd", False))
        for row in range(n):
            mrow, lrow = mask[row], layer[row]
            for col in range(n):
                if lrow[col]:
                    mrow[col] = 1
    ink = sx = sy = 0
    cols, rows = [], []
    for row in range(n):
        for col in range(n):
            if mask[row][col]:
                ink += 1
                sx += col + 0.5
                sy += row + 0.5
                cols.append(col)
                rows.append(row)
    if not ink:
        return None
    to = lambda v, o: o + v / scale
    return {
        "bbox": (to(min(cols), x0), to(min(rows), y0), to(max(cols) + 1, x0), to(max(rows) + 1, y0)),
        "coverage": ink / (n * n),
        "centroid": (to(sx / ink, x0), to(sy / ink, y0)),
    }
