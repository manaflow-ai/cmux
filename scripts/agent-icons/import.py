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

Each `paths` entry concatenates the listed source paths into one path; without `paths` every
source path is kept. svgo (pinned, run with bunx) minimizes the result. Nothing is redrawn.

Needs network, bun and python3. Usage:
    scripts/agent-icons/import.py              # rewrite every svg/<brand>.svg
    scripts/agent-icons/import.py --brand kiro # one brand
    scripts/agent-icons/import.py --check      # fail when a re-import differs from the committed file
Then run scripts/agent-icons/generate.py.
"""
import argparse
import concurrent.futures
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
        with zipfile.ZipFile(io.BytesIO(data)) as zf:
            data = zf.read(spec["zip"])
    return data.decode()


_ATTR_RE_CACHE = {}
_TAG_KIND_RE = re.compile(r"<(\w+)")
_SHAPES_RE = re.compile(r"<(?:path|rect|circle)\b[^>]*?/?>", re.S)
_PATHS_RE = re.compile(r"<path\b[^>]*?/?>", re.S)
_SVG_TAG_RE = re.compile(r"<svg\b[^>]*>")


def attr(tag, name):
    rx = _ATTR_RE_CACHE.get(name)
    if rx is None:
        rx = re.compile(r'\s%s=(["\'])(.*?)\1' % re.escape(name), re.S)
        _ATTR_RE_CACHE[name] = rx
    m = rx.search(tag)
    return m.group(2) if m else None


def num(tag, name, default=0.0):
    value = attr(tag, name)
    return float(value) if value is not None else default


def shape_path(tag):
    kind = _TAG_KIND_RE.match(tag).group(1)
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
    tags = (_SHAPES_RE if recipe.get("shapes") else _PATHS_RE).findall(text)
    view_box = recipe.get("viewBox") or attr(_SVG_TAG_RE.search(text).group(0), "viewBox")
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


_PARSE_PATH = None


def load_path_tools():
    global _PARSE_PATH
    if _PARSE_PATH is None:
        spec = importlib.util.spec_from_file_location("build_pack", REPO / "scripts/icons/build_pack.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _PARSE_PATH = module.parse_path
    return _PARSE_PATH


def simplify(d, tolerance, transform=None):
    """Ramer-Douglas-Peucker on each run of straight segments; curves stay as they are.

    For traced artwork whose outline is a staircase of tiny steps (the Hermes wing):
    steps smaller than `tolerance` view-box units cannot show at small sizes.
    """
    parse_path = load_path_tools()
    out, run = [], []

    def flush():
        n = len(run)
        if n <= 1:
            run.clear()
            return
        if n == 2:
            x, y = run[1]
            out.append(f"L{x:g} {y:g}")
            run.clear()
            return
        keep = bytearray(n)
        keep[0] = 1
        keep[n - 1] = 1
        stack = [(0, n - 1)]
        while stack:
            lo, hi = stack.pop()
            if hi - lo < 2:
                continue
            x1, y1 = run[lo]
            x2, y2 = run[hi]
            dx = x2 - x1
            dy = y2 - y1
            norm = (dx * dx + dy * dy) ** 0.5 or 1e-9
            index = lo
            worst = -1.0
            for i in range(lo + 1, hi):
                px, py = run[i]
                # Preserve the recursive implementation's evaluation order at tolerance boundaries.
                num_d = abs(dy * px - dx * py + x2 * y1 - y2 * x1)
                if num_d > worst:
                    index = i
                    worst = num_d
            if worst / norm > tolerance:
                keep[index] = 1
                stack.append((index, hi))
                stack.append((lo, index))
        for i in range(1, n):
            if keep[i]:
                x, y = run[i]
                out.append(f"L{x:g} {y:g}")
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


def minimize(raw, precision, workdir, slot=0):
    source = workdir / f"in-{slot}.svg"
    target = workdir / f"out-{slot}.svg"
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
        all_jobs = []
        for brand in manifest["brands"]:
            if args.brand and brand["id"] not in args.brand:
                continue
            all_jobs.append((brand["id"], brand["import"], f"{brand['id']}.svg"))
            if "small" in brand:
                all_jobs.append((brand["id"] + " small", brand["small"]["import"], f"{brand['id']}.small.svg"))
        built = [(label, recipe, filename, build(label, recipe, cache)) for label, recipe, filename in all_jobs]
        if len(built) > 1:
            workers = min(8, len(built))
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                svgs = list(pool.map(
                    lambda item: minimize(item[1][3], item[1][1].get("precision", 2), workdir, item[0]),
                    enumerate(built),
                ))
        else:
            svgs = [minimize(raw, recipe.get("precision", 2), workdir, 0) for _, recipe, _, raw in built]
        for (label, _, filename, _), svg in zip(built, svgs):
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
