#!/usr/bin/env python3
"""The UX parity gate's verdict: one list's states on the shipped app and on the head, pixel by pixel.

Rule 8 of cmux-next-ios/docs/infinite-lists.md ("the look does not change"). The fleet step
`cmux-next-ios-sim.sh ux-parity` (cmux-next-ios/verify/ux-parity/README.md) runs one parity UI suite
against the base app and the head app on one simulator and exports each run's attachments
(`xcresulttool export attachments`: manifest.json plus files). Each still is named
`uistate~~GROUP~~STATE~~LOOK` (UIStateCaptureCase), or `uimiss~~GROUP~~STATE~~LOOK~~WHY` when the
suite could not reach the state. This script pairs the base's and the head's stills by STATE and
LOOK and writes, under --out:

- REPORT.md: the pass/fail table (changed pixels, where, verdict) and the rule it applied;
- verdict.json: the same, for tools;
- STATE-LOOK-before.png, STATE-LOOK-after.png, STATE-LOOK-diff.png: the base, the head, and the head
  washed out with every differing pixel in magenta (masked areas tinted cyan).

A pixel differs when some channel moves by more than --tolerance (of 255). A pair passes when at
most --max-ratio of its unmasked pixels differ. The status bar (--mask-top-pt) is masked, and so is
each --mask X,Y,W,H (points; e.g. a caret). A state missing or missed on either side fails. Exit 0
when every pair passes, 1 when one fails, 2 on bad input.

    ios_ux_parity.py --base ui-base-attachments --head ui-attachments --group workspaces-parity \
        --out ux-parity

Standard library only (no Pillow on the fleet's Macs or the Linux lanes); the PNG decoder is
ios_gate_screen_diff.py's. Tests: tests/test_ios_ux_parity.py.
"""

from __future__ import annotations

import argparse
import json
import shutil
import struct
import sys
import zlib
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ios_gate_screen_diff as gate  # noqa: E402

TOLERANCE = 16  # ios_gate_screen_diff's measured antialiasing noise
# 1% of the unmasked pixels. Measured 2026-12-03 on Workspaces (cmux-next-ios/verify/ux-parity/README.md):
# two runs of one tree differ by at most 0.43% (the working rows' spinner and shimmer), and the smallest real
# change the gate caught, shipped list against the PagedList port, was 1.46%. 0.5% sat 0.07% above the noise.
MAX_RATIO = 0.01
# The status bar's height on a Dynamic Island iPhone (62 pt on iPhone 16/17 Pro); the clock, signal and battery.
MASK_TOP_PT = 62.0
# Portrait pixel width to the screen's point width (scale = px / pt).
POINT_WIDTHS = {750: 375, 828: 414, 1080: 360, 1125: 375, 1170: 390, 1179: 393, 1206: 402, 1242: 414,
                1260: 420, 1284: 428, 1290: 430, 1320: 440, 2048: 1024, 2064: 1032}
# Rows with differences closer than this (points) are one band in the report.
BAND_GAP_PT = 6.0

MAGENTA = b"\xff\x00\xff\xff"
WASH = bytes(255 - ((255 - v) * 30) // 100 for v in range(256))  # head image at 30% contrast
CYAN_WASH = bytes(min(255, v // 2 + 100) for v in range(256))


@dataclass
class Pair:
    state: str
    look: str
    base: Path | None = None
    head: Path | None = None
    base_miss: str | None = None
    head_miss: str | None = None
    verdict: str = "FAIL"
    ratio: float | None = None
    differing: int = 0
    box_pt: list[float] | None = None
    bands_pt: list[list[float]] = field(default_factory=list)
    note: str = ""


def parse_name(name: str, group: str) -> tuple[str, str, str | None] | None:
    """(state, look, miss reason or None) for a still of `group`, else None."""
    parts = name.split("~~")
    if len(parts) >= 4 and parts[0] == "uistate" and parts[1] == group:
        return parts[2], parts[3], None
    if len(parts) >= 5 and parts[0] == "uimiss" and parts[1] == group:
        return parts[2], parts[3], "~~".join(parts[4:]) or "missed"
    return None


def collect(directory: Path, group: str) -> dict[tuple[str, str], tuple[Path, str | None]]:
    """(state, look) -> (still, miss reason) for one run's exported attachments."""
    out: dict[tuple[str, str], tuple[Path, str | None]] = {}
    for name, path in gate.load_screens(directory).items():
        parsed = parse_name(name.split("#")[0], group)
        if parsed:
            state, look, miss = parsed
            out[(state, look)] = (path, miss)
    return out


def groups_in(directory: Path) -> set[str]:
    """The still groups (uistate~~GROUP~~... / uimiss~~GROUP~~...) in one run's attachments."""
    found: set[str] = set()
    for name in gate.load_screens(directory):
        parts = name.split("~~")
        if len(parts) >= 4 and parts[0] in ("uistate", "uimiss"):
            found.add(parts[1])
    return found


def retarget(xctestrun: Path, out: Path, app: Path) -> int:
    """Write `xctestrun` to `out` with its UI tests' target app (every path naming CmuxMobileApp.app under
    __TESTROOT__) pointed at `app`: the same test runner drives another build of the app. xcodebuild reads
    __TESTROOT__ as the folder holding the .xctestrun, so every other __TESTROOT__ path (the test runner, its
    bundle) is made absolute against the original's folder: `out` may live anywhere."""
    import plistlib
    data = plistlib.loads(xctestrun.read_bytes())
    root = str(xctestrun.resolve().parent)
    replaced = 0

    def walk(node):
        nonlocal replaced
        if isinstance(node, dict):
            return {k: walk(v) for k, v in node.items()}
        if isinstance(node, list):
            return [walk(v) for v in node]
        if isinstance(node, str) and "__TESTROOT__" in node:
            _, sep, rest = node.partition("/CmuxMobileApp.app")
            if node.startswith("__TESTROOT__/") and sep and (rest == "" or rest.startswith("/")):
                replaced += 1
                return str(app) + rest
            return node.replace("__TESTROOT__", root)
        return node

    data = walk(data)
    if not replaced:
        print(f"ios_ux_parity: {xctestrun} names no __TESTROOT__/.../CmuxMobileApp.app", file=sys.stderr)
        return 1
    out.write_bytes(plistlib.dumps(data))
    print(f"ios_ux_parity: {replaced} target app path(s) -> {app}")
    return 0


def write_png(path: Path, width: int, height: int, rows: list[bytes]) -> None:
    """An 8-bit RGBA PNG, every row filter 0."""
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + row for row in rows)
    data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))
    path.write_bytes(data)


def scale_of(width: int) -> float:
    return width / POINT_WIDTHS[width] if width in POINT_WIDTHS else 3.0


def mask_spans(width: int, height: int, scale: float, top_pt: float,
               rects_pt: list[tuple[float, float, float, float]]) -> list[list[tuple[int, int]]]:
    """Per row, the masked [x0, x1) pixel spans."""
    spans: list[list[tuple[int, int]]] = [[] for _ in range(height)]
    top = min(height, int(round(top_pt * scale)))
    for y in range(top):
        spans[y].append((0, width))
    for x, y, w, h in rects_pt:
        x0, x1 = max(0, int(x * scale)), min(width, int((x + w) * scale + 0.999))
        y0, y1 = max(0, int(y * scale)), min(height, int((y + h) * scale + 0.999))
        for row in range(y0, y1):
            if x1 > x0:
                spans[row].append((x0, x1))
    # Overlapping masks (the status bar and a rect) count once.
    merged: list[list[tuple[int, int]]] = []
    for row_spans in spans:
        out: list[tuple[int, int]] = []
        for a, b in sorted(row_spans):
            if out and a <= out[-1][1]:
                out[-1] = (out[-1][0], max(out[-1][1], b))
            else:
                out.append((a, b))
        merged.append(out)
    return merged


def masked(x: int, spans: list[tuple[int, int]]) -> bool:
    return any(a <= x < b for a, b in spans)


def compare(pair: Pair, out: Path, tolerance: int, max_ratio: float, top_pt: float,
            rects_pt: list[tuple[float, float, float, float]]) -> None:
    stem = f"{pair.state}-{pair.look}"
    if pair.base:
        shutil.copyfile(pair.base, out / f"{stem}-before.png")
    if pair.head:
        shutil.copyfile(pair.head, out / f"{stem}-after.png")
    if not pair.base or not pair.head:
        pair.note = f"no {'base' if not pair.base else 'head'} still"
        return
    if pair.base_miss or pair.head_miss:
        pair.note = "; ".join(f"{side} missed the state: {why}" for side, why in
                              (("base", pair.base_miss), ("head", pair.head_miss)) if why)
        return
    try:
        base = gate.read_png(pair.base.read_bytes())
        head = gate.read_png(pair.head.read_bytes())
    except (gate.ImageError, struct.error, ValueError) as error:
        pair.note = f"unreadable still: {error}"
        return
    if (base.width, base.height) != (head.width, head.height):
        pair.note = f"size {base.width}x{base.height} -> {head.width}x{head.height}"
        pair.ratio = 1.0
        return
    width, height = head.width, head.height
    scale = scale_of(width)
    spans = mask_spans(width, height, scale, top_pt, rects_pt)
    base_rows = gate._rows(base)
    same_format = (base.bpp, base.palette) == (head.bpp, head.palette)
    head_rows = gate._rows(head, base, base_rows) if same_format else gate._rows(head)
    differing = 0
    counted = 0
    min_x, min_y, max_x, max_y = width, height, -1, -1
    hit_rows: list[int] = []
    diff_rows: list[bytes] = []
    for y in range(height):
        h = gate._rgba(head_rows[y], head)
        row_spans = spans[y]
        masked_px = sum(b - a for a, b in row_spans) if row_spans else 0
        counted += width - min(width, masked_px)
        washed = bytearray(h.translate(WASH))
        for a, b in row_spans:
            washed[a * 4:b * 4] = h[a * 4:b * 4].translate(CYAN_WASH)
        if same_format and base_rows[y] == head_rows[y]:
            diff_rows.append(bytes(washed))
            continue
        bb = gate._rgba(base_rows[y], base)
        if bb == h:
            diff_rows.append(bytes(washed))
            continue
        row_hits = 0
        for x in range(width):
            i = x * 4
            if bb[i:i + 4] == h[i:i + 4]:
                continue
            if (abs(bb[i] - h[i]) > tolerance or abs(bb[i + 1] - h[i + 1]) > tolerance
                    or abs(bb[i + 2] - h[i + 2]) > tolerance or abs(bb[i + 3] - h[i + 3]) > tolerance):
                if row_spans and masked(x, row_spans):
                    continue
                row_hits += 1
                washed[i:i + 4] = MAGENTA
                min_x = min(min_x, x)
                max_x = max(max_x, x)
        if row_hits:
            differing += row_hits
            min_y = min(min_y, y)
            max_y = y
            hit_rows.append(y)
        diff_rows.append(bytes(washed))
    write_png(out / f"{stem}-diff.png", width, height, diff_rows)
    pair.differing = differing
    pair.ratio = differing / counted if counted else 0.0
    if differing:
        pair.box_pt = [round(min_x / scale, 1), round(min_y / scale, 1),
                       round((max_x - min_x + 1) / scale, 1), round((max_y - min_y + 1) / scale, 1)]
        gap = BAND_GAP_PT * scale
        bands: list[list[int]] = []
        for y in hit_rows:
            if bands and y - bands[-1][1] <= gap:
                bands[-1][1] = y
            else:
                bands.append([y, y])
        pair.bands_pt = [[round(a / scale, 1), round((b + 1) / scale, 1)] for a, b in bands]
    pair.verdict = "PASS" if pair.ratio <= max_ratio else "FAIL"


def report(pairs: list[Pair], args: argparse.Namespace) -> str:
    passed = sum(p.verdict == "PASS" for p in pairs)
    lines = [
        f"# UX parity: {args.group}",
        "",
        f"Base `{args.base_ref or args.base}` against head `{args.head_ref or args.head}`. "
        f"A pixel differs when a channel moves more than {args.tolerance}/255; a state passes when at most "
        f"{args.max_ratio:.2%} of its unmasked pixels differ. Masked: the top {args.mask_top_pt:g} pt (status bar)"
        + (f" and {len(args.mask)} more rect(s)" if args.mask else "") + ".",
        "",
        f"**{'PASS' if passed == len(pairs) and pairs else 'FAIL'}**: {passed} of {len(pairs)} states pass.",
        "",
        "| State | Look | Changed pixels | Where (pt: x, y, w, h) | Bands (pt, y from-to) | Verdict | Files |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ]
    for p in pairs:
        stem = f"{p.state}-{p.look}"
        changed = "-" if p.ratio is None else f"{p.ratio:.3%} ({p.differing})"
        where = "-" if not p.box_pt else ", ".join(f"{v:g}" for v in p.box_pt)
        bands = "-" if not p.bands_pt else "; ".join(f"{a:g}-{b:g}" for a, b in p.bands_pt[:6]) + (
            f" (+{len(p.bands_pt) - 6})" if len(p.bands_pt) > 6 else "")
        verdict = p.verdict + (f": {p.note}" if p.note else "")
        files = f"`{stem}-before.png`, `{stem}-after.png`" + (f", `{stem}-diff.png`" if p.ratio is not None and p.note == "" else "")
        lines.append(f"| {p.state} | {p.look} | {changed} | {where} | {bands} | {verdict} | {files} |")
    return "\n".join(lines) + "\n"


def parse_rect(text: str) -> tuple[float, float, float, float]:
    try:
        x, y, w, h = (float(v) for v in text.split(","))
    except ValueError as error:
        raise argparse.ArgumentTypeError(f"--mask wants X,Y,W,H in points, got {text!r}") from error
    return x, y, w, h


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["retarget"]:
        if len(argv) != 4:
            print("usage: ios_ux_parity.py retarget XCTESTRUN OUT APP", file=sys.stderr)
            return 2
        return retarget(Path(argv[1]), Path(argv[2]), Path(argv[3]))
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--base", type=Path, required=True, help="the base run's exported attachments")
    ap.add_argument("--head", type=Path, required=True, help="the head run's exported attachments")
    ap.add_argument("--group", default="", help="the suite's still group, e.g. workspaces-parity (default: the one "
                    "group the stills name)")
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--base-ref", default="")
    ap.add_argument("--head-ref", default="")
    ap.add_argument("--tolerance", type=int, default=TOLERANCE)
    ap.add_argument("--max-ratio", type=float, default=MAX_RATIO)
    ap.add_argument("--mask-top-pt", type=float, default=MASK_TOP_PT)
    ap.add_argument("--mask", type=parse_rect, action="append", default=[])
    args = ap.parse_args(argv)
    for side in (args.base, args.head):
        if not side.is_dir():
            print(f"ios_ux_parity: {side} is not a directory", file=sys.stderr)
            return 2
    if not args.group:
        groups = sorted(groups_in(args.base) | groups_in(args.head))
        if len(groups) != 1:
            print(f"ios_ux_parity: want one still group, found {groups or 'none'}; name it with --group",
                  file=sys.stderr)
            return 2
        args.group = groups[0]
    base = collect(args.base, args.group)
    head = collect(args.head, args.group)
    if not base and not head:
        print(f"ios_ux_parity: no {args.group} stills in {args.base} or {args.head}", file=sys.stderr)
        return 2
    args.out.mkdir(parents=True, exist_ok=True)
    # The suite's order (manifest order of the head, then the base), each state's looks together.
    order: list[tuple[str, str]] = []
    for key in list(head) + list(base):
        if key not in order:
            order.append(key)
    first: dict[str, int] = {}
    for i, (state, _) in enumerate(order):
        first.setdefault(state, i)
    order.sort(key=lambda k: (first[k[0]], k[1]))
    pairs: list[Pair] = []
    for state, look in order:
        pair = Pair(state, look)
        if (state, look) in base:
            pair.base, pair.base_miss = base[(state, look)]
        if (state, look) in head:
            pair.head, pair.head_miss = head[(state, look)]
        compare(pair, args.out, args.tolerance, args.max_ratio, args.mask_top_pt, args.mask)
        pairs.append(pair)
        print(f"{pair.state} {pair.look}: {pair.verdict}"
              + ("" if pair.ratio is None else f" {pair.ratio:.3%}") + (f" ({pair.note})" if pair.note else ""))
    text = report(pairs, args)
    (args.out / "REPORT.md").write_text(text)
    verdict = {
        "group": args.group, "base_ref": args.base_ref, "head_ref": args.head_ref,
        "tolerance": args.tolerance, "max_ratio": args.max_ratio, "mask_top_pt": args.mask_top_pt,
        "masks_pt": args.mask, "pass": all(p.verdict == "PASS" for p in pairs),
        "states": [{"state": p.state, "look": p.look, "verdict": p.verdict, "ratio": p.ratio,
                    "differing": p.differing, "box_pt": p.box_pt, "bands_pt": p.bands_pt, "note": p.note}
                   for p in pairs],
    }
    (args.out / "verdict.json").write_text(json.dumps(verdict, indent=2) + "\n")
    return 0 if verdict["pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
