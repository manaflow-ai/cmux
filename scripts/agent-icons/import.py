#!/usr/bin/env python3
"""Re-imports the agent brand SVGs in design/agent-icons/svg/ from their owners' files.

Each brand's `import` recipe in design/agent-icons/manifest.json names where the official
artwork lives and which paths make the mark:

    "import": {
      "fetch": {"url": ...} | {"url": ..., "zip": member} | {"npm": "pkg@ver", "member": path, "extract": regex},
      "shapes": true,           # number <rect>/<circle> too (default: <path> elements only)
      "paths": [{"from": [i, ...], "fillRule": "evenodd", "opacity": "0", "strokeWidth": "3.5"}],
      "viewBox": "x y w h",     # the crop to the glyph (default: the file's own)
      "transform": "...",       # applied to every path (svgo folds it in)
      "precision": 2,           # decimals svgo keeps
      "simplify": 0.4           # optional: drop staircase steps under 0.4 units (traced art)
    }

A brand whose mark is unreadable at 16 pt also has `"small": {"import": {...}, "source": {...}}`,
written to svg/<brand>.small.svg: the owner's simpler artwork for small sizes.

A brand whose official color art fills the mark with blurred shapes (Antigravity's arch) has
`"color": {"glows": {"fetch": ..., "precision": 2}}`, written to glows/<brand>.svg: every
`<g filter>` shape of the owner's full-color file (ellipses become paths, transforms folded in),
its fill and its feGaussianBlur deviation and region, unchanged. The brand style lays them over
the mark, clipped to it, as the owner's file masks them.

Each `paths` entry concatenates the listed source paths into one path; without `paths` every
source path is kept. svgo (pinned, run with bunx) minimizes the result. Nothing is redrawn.

Needs network, bun and python3. Usage:
    scripts/agent-icons/import.py              # rewrite every svg/<brand>.svg
    scripts/agent-icons/import.py --brand kiro # one brand
    scripts/agent-icons/import.py --check      # fail when a re-import differs from the committed file
Then run scripts/agent-icons/generate.py.
"""
import argparse
import gzip
import importlib.util
import io
import os
import json
import re
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SOURCE = REPO / "design" / "agent-icons"
SVGO = "svgo@4.1.0"
UA = {"User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/130 Safari/537.36"}
SVGO_CONFIG = """
const p = Number(process.env.SVGO_PRECISION ?? 2);
export default {
  multipass: true,
  floatPrecision: p,
  plugins: [
    { name: 'preset-default', params: { overrides: { convertPathData: { floatPrecision: p }, mergePaths: false,
      removeHiddenElems: false, convertColors: { currentColor: false } } } },
    'removeDimensions',
    { name: 'removeAttrs', params: { attrs: ['class', 'data-.*', 'id', 'style', 'clip-rule'] } },
  ],
};
"""


def download(url, attempts=5):
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=120) as response:
                data = response.read()
                # Some hosts send gzip whatever the request accepts.
                return gzip.decompress(data) if data[:2] == b"\x1f\x8b" else data
        except urllib.error.HTTPError as error:
            if error.code != 429 or attempt == attempts - 1:
                raise
            # A one-shot import, not runtime code: wait out the host's rate limit and retry.
            time.sleep(int(error.headers.get("Retry-After") or 0) or 10 * (attempt + 1))


def fetch(spec, cache):
    if "npm" in spec:
        name = spec["npm"]
        if name not in cache:
            meta = json.loads(subprocess.check_output(["npm", "view", name, "dist.tarball", "--json"], text=True))
            cache[name] = download(meta if isinstance(meta, str) else meta[-1])
        with tarfile.open(fileobj=io.BytesIO(cache[name])) as tar:
            text = tar.extractfile(spec["member"]).read().decode()
        if "extract" in spec:
            text = json.loads('"' + re.search(spec["extract"], text, re.S).group(1) + '"')
        return text
    if spec["url"] not in cache:
        cache[spec["url"]] = download(spec["url"])
    data = cache[spec["url"]]
    if "zip" in spec:
        data = zipfile.ZipFile(io.BytesIO(data)).read(spec["zip"])
    return data.decode()


def attr(tag, name):
    m = re.search(r'\s%s=(["\'])(.*?)\1' % re.escape(name), tag, re.S)
    return m.group(2) if m else None


def num(tag, name, default=0.0):
    value = attr(tag, name)
    return float(value) if value is not None else default


def shape_path(tag):
    kind = re.match(r"<(\w+)", tag).group(1)
    if kind == "path":
        return attr(tag, "d")
    if kind == "rect":
        x, y, w, h = num(tag, "x"), num(tag, "y"), num(tag, "width"), num(tag, "height")
        r = num(tag, "rx", num(tag, "ry"))
        if not r:
            return f"M{x:g} {y:g}h{w:g}v{h:g}h{-w:g}z"
        return (f"M{x + r:g} {y:g}h{w - 2 * r:g}q{r:g} 0 {r:g} {r:g}v{h - 2 * r:g}q0 {r:g} -{r:g} {r:g}"
                f"h-{w - 2 * r:g}q-{r:g} 0 -{r:g} -{r:g}v-{h - 2 * r:g}q0 -{r:g} {r:g} -{r:g}z")
    if kind == "circle":
        cx, cy, r = num(tag, "cx"), num(tag, "cy"), num(tag, "r")
        return f"M{cx - r:g} {cy:g}a{r:g} {r:g} 0 1 0 {2 * r:g} 0a{r:g} {r:g} 0 1 0 -{2 * r:g} 0z"
    raise ValueError(kind)


def build(brand, recipe, cache):
    text = fetch(recipe["fetch"], cache)
    pattern = r"<(?:path|rect|circle)\b[^>]*?/?>" if recipe.get("shapes") else r"<path\b[^>]*?/?>"
    tags = re.findall(pattern, text, re.S)
    view_box = recipe.get("viewBox") or attr(re.search(r"<svg\b[^>]*>", text).group(0), "viewBox")
    groups = recipe.get("paths") or [{"from": [i], "fillRule": attr(t, "fill-rule")} for i, t in enumerate(tags)]
    body = []
    for group in groups:
        d = "".join(shape_path(tags[i]) for i in group["from"])
        if recipe.get("simplify"):
            d = simplify(d, float(recipe["simplify"]))
        attrs = ""
        if group.get("fillRule") == "evenodd":
            attrs += ' fill-rule="evenodd"'
        if group.get("opacity") is not None:
            attrs += f' opacity="{group["opacity"]}"'
        if group.get("strokeWidth"):
            attrs += f' fill="none" stroke="currentColor" stroke-width="{group["strokeWidth"]}"'
        body.append(f'<path{attrs} d="{d}"/>')
    inner = "".join(body)
    if recipe.get("transform"):
        inner = f'<g transform="{recipe["transform"]}">{inner}</g>'
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view_box}" fill="currentColor">{inner}</svg>'


GLOW_SVG_NS = "{http://www.w3.org/2000/svg}"
KAPPA = 0.5522847498


def affine(transform):
    """The 2x3 matrix of an SVG transform list (matrix, translate, rotate, scale)."""
    import math
    m = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]

    def mul(a, b):
        return [a[0] * b[0] + a[2] * b[1], a[1] * b[0] + a[3] * b[1], a[0] * b[2] + a[2] * b[3],
                a[1] * b[2] + a[3] * b[3], a[0] * b[4] + a[2] * b[5] + a[4], a[1] * b[4] + a[3] * b[5] + a[5]]

    for name, args in re.findall(r"(\w+)\s*\(([^)]*)\)", transform or ""):
        v = [float(x) for x in re.split(r"[\s,]+", args.strip()) if x]
        if name == "matrix":
            step = v
        elif name == "translate":
            step = [1, 0, 0, 1, v[0], v[1] if len(v) > 1 else 0]
        elif name == "scale":
            step = [v[0], 0, 0, v[1] if len(v) > 1 else v[0], 0, 0]
        elif name == "rotate":
            a = math.radians(v[0])
            cx, cy = (v[1], v[2]) if len(v) == 3 else (0, 0)
            step = mul(mul([1, 0, 0, 1, cx, cy], [math.cos(a), math.sin(a), -math.sin(a), math.cos(a), 0, 0]),
                       [1, 0, 0, 1, -cx, -cy])
        else:
            raise ValueError(f"transform {name}")
        m = mul(m, step)
    return m


def glow_shape(element, precision):
    """An ellipse or path as absolute M/C/L/Z data with its transform folded in."""
    tag = element.tag.replace(GLOW_SVG_NS, "")
    if tag == "ellipse":
        cx, cy, rx, ry = (float(element.get(k)) for k in ("cx", "cy", "rx", "ry"))
        kx, ky = rx * KAPPA, ry * KAPPA
        segments = [("M", [(cx + rx, cy)]),
                    ("C", [(cx + rx, cy + ky), (cx + kx, cy + ry), (cx, cy + ry)]),
                    ("C", [(cx - kx, cy + ry), (cx - rx, cy + ky), (cx - rx, cy)]),
                    ("C", [(cx - rx, cy - ky), (cx - kx, cy - ry), (cx, cy - ry)]),
                    ("C", [(cx + kx, cy - ry), (cx + rx, cy - ky), (cx + rx, cy)]), ("Z", [])]
    elif tag == "path":
        segments = [(seg[0], list(seg[1:])) for seg in load_path_tools()(element.get("d"))]
    else:
        raise ValueError(f"glow shape {tag}")
    m = affine(element.get("transform"))

    def point(x, y):
        return f"{round(m[0] * x + m[2] * y + m[4], precision):g} {round(m[1] * x + m[3] * y + m[5], precision):g}"

    return "".join(op + " ".join(point(x, y) for x, y in pts) for op, pts in segments)


def build_glows(recipe, view_box, cache):
    """glows/<brand>.svg from the owner's full-color file: each <g filter> shape, its fill and blur."""
    import xml.etree.ElementTree as ET
    root = ET.fromstring(fetch(recipe["fetch"], cache))
    precision = recipe.get("precision", 2)
    filters = {f.get("id"): f for f in root.iter(GLOW_SVG_NS + "filter")}
    if any(g.get("transform") for g in root.iter(GLOW_SVG_NS + "g")):
        raise ValueError("a <g transform> in the color file: fold group transforms in before importing")
    defs, body = [], []
    for group in root.iter(GLOW_SVG_NS + "g"):
        ref = re.fullmatch(r"url\(#(.+)\)", group.get("filter") or "")
        if not ref:
            continue
        source = filters[ref.group(1)]
        blur = source.find(GLOW_SVG_NS + "feGaussianBlur")
        shapes = list(group)
        # Only the shape's own transform is folded in: refuse a layout this importer would misplace.
        if len(shapes) != 1 or group.get("transform") or len(source) != 1:
            raise ValueError(f"<g filter={group.get('filter')}>: expected one shape, no group transform, one feGaussianBlur")
        (shape,) = shapes
        fid = f"g{len(defs)}"
        region = " ".join(f'{k}="{round(float(source.get(k)), precision):g}"' for k in ("x", "y", "width", "height"))
        defs.append(f'<filter id="{fid}" {region} filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB">'
                    f'<feGaussianBlur stdDeviation="{round(float(blur.get("stdDeviation")), precision):g}"/></filter>')
        body.append(f'<path d="{glow_shape(shape, precision)}" fill="{shape.get("fill").upper()}" filter="url(#{fid})"/>')
    if not body:
        raise ValueError("no <g filter> shapes in the color file")
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view_box}"><defs>{"".join(defs)}</defs>'
            f'{"".join(body)}</svg>\n')


def load_path_tools():
    spec = importlib.util.spec_from_file_location("build_pack", REPO / "scripts/icons/build_pack.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.parse_path


def simplify(d, tolerance, transform=None):
    """Ramer-Douglas-Peucker on each run of straight segments; curves stay as they are.

    For traced artwork whose outline is a staircase of tiny steps (the Hermes wing):
    steps smaller than `tolerance` view-box units cannot show at small sizes.
    """
    parse_path = load_path_tools()

    def rdp(points):
        if len(points) < 3:
            return points
        (x1, y1), (x2, y2) = points[0], points[-1]
        dx, dy = x2 - x1, y2 - y1
        norm = (dx * dx + dy * dy) ** 0.5 or 1e-9
        index, worst = 0, -1.0
        for i in range(1, len(points) - 1):
            px, py = points[i]
            distance = abs(dy * px - dx * py + x2 * y1 - y2 * x1) / norm
            if distance > worst:
                index, worst = i, distance
        if worst <= tolerance:
            return [points[0], points[-1]]
        return rdp(points[:index + 1])[:-1] + rdp(points[index:])

    out, run = [], []

    def flush():
        if len(run) > 1:
            out.extend(f"L{x:g} {y:g}" for x, y in rdp(run)[1:])
        run.clear()

    for seg in parse_path(d):
        if seg[0] == "M":
            flush()
            out.append(f"M{seg[1][0]:g} {seg[1][1]:g}")
            run.append(seg[1])
        elif seg[0] == "L":
            if not run:
                run.append(seg[1])
            else:
                run.append(seg[1])
        elif seg[0] == "C":
            flush()
            out.append("C" + " ".join(f"{x:g} {y:g}" for x, y in seg[1:]))
            run.append(seg[3])
        else:
            flush()
            out.append("Z")
    flush()
    return "".join(out)


def minimize(raw, precision, workdir):
    source = workdir / "in.svg"
    target = workdir / "out.svg"
    source.write_text(raw)
    subprocess.run(["bunx", SVGO, "--config", str(workdir / "svgo.config.mjs"), str(source), "-o", str(target)],
                   check=True, stdout=subprocess.DEVNULL, env={**os.environ, "SVGO_PRECISION": str(precision)})
    return target.read_text()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--brand", action="append", help="only these brand ids")
    parser.add_argument("--check", action="store_true", help="compare with the committed files; write nothing")
    args = parser.parse_args()
    manifest = json.loads((SOURCE / "manifest.json").read_text())
    cache, differs = {}, []
    with tempfile.TemporaryDirectory() as tmp:
        workdir = Path(tmp)
        (workdir / "svgo.config.mjs").write_text(SVGO_CONFIG)
        for brand in manifest["brands"]:
            if args.brand and brand["id"] not in args.brand:
                continue
            if "own" in brand["import"]:
                continue  # cmux's own art: svg/<id>.svg is the source
            jobs = [(brand["id"], brand["import"], f"{brand['id']}.svg")]
            if "small" in brand:
                jobs.append((brand["id"] + " small", brand["small"]["import"], f"{brand['id']}.small.svg"))
            glows = brand.get("color", {}).get("glows")
            if glows:
                svg = build_glows(glows, brand["import"]["viewBox"], cache)
                path = SOURCE / "glows" / f"{brand['id']}.svg"
                if args.check:
                    if not path.exists() or path.read_text() != svg:
                        differs.append(brand["id"] + " glows")
                else:
                    path.parent.mkdir(exist_ok=True)
                    path.write_text(svg)
                print(f"{brand['id'] + ' glows':18} {len(svg.encode()):6d} B")
            for label, recipe, filename in jobs:
                svg = minimize(build(label, recipe, cache), recipe.get("precision", 2), workdir)
                path = SOURCE / "svg" / filename
                if args.check:
                    if not path.exists() or path.read_text() != svg:
                        differs.append(label)
                    print(f"{label:18} {len(svg.encode()):6d} B {'differs' if label in differs else 'same'}")
                else:
                    path.write_text(svg)
                    print(f"{label:18} {len(svg.encode()):6d} B")
    if differs:
        print("re-import differs for: " + ", ".join(differs), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
