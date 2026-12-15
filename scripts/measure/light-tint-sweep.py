#!/usr/bin/env python3
"""light-tint-sweep: WCAG contrast of secondary and tertiary text over a background picture, for every shipped
theme, on a Settings card and on the bare window, at each picture's worst pixel.

Leo, 2026-12-11 (on cmux#80104): "but i think you guys should be testing it with other themes too".

It mirrors the app's model: the window lays the theme background at ThemeTokens.wallpaperTintOpacity over the
picture, and a light theme's card lays it again at WindowBackdrop.lightCardLift(_:tint:) (the least lift from 0.6
up, at most 0.92, that keeps secondary 4.7:1 and tertiary 3.2:1 over black) with the 4.5% ink film the web card
mixes in. Tokens come from webviews/scripts/light-tint-sweep-tokens.ts (the gallery's port of ThemeTokens.derive).

    uv run --with pillow scripts/measure/light-tint-sweep.py [PICTURE ...] [--json OUT]

Pictures default to the gallery's art fixtures plus a black frame (the worst pixel any picture can have).
Exit 1 when a light theme's card drops below 4.5:1 (secondary) or 3:1 (tertiary) on any picture.
"""
import argparse, json, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "webviews/src/gallery/fixtures/art"
FLOOR, CEILING, SEC, TER = 0.6, 0.92, 4.7, 3.2


def lin(c): return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
def lum(p): return 0.2126 * lin(p[0]) + 0.7152 * lin(p[1]) + 0.0722 * lin(p[2])
def contrast(a, b):
    x, y = lum(a), lum(b)
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
def over(top, alpha, bottom): return tuple(alpha * t + (1 - alpha) * b for t, b in zip(top, bottom))


def lift(theme):
    """WindowBackdrop.lightCardLift(_:tint:)."""
    s, tint = theme["surface"], theme["tint"]
    def holds(l):
        k = l + (1 - l) * tint
        g = tuple(k * v for v in s)
        return contrast(theme["secondary"], g) >= SEC and contrast(theme["tertiary"], g) >= TER
    if holds(FLOOR): return FLOOR
    lo, hi = FLOOR, CEILING
    for _ in range(24):
        mid = (lo + hi) / 2
        lo, hi = (lo, mid) if holds(mid) else (mid, hi)
    return hi


def card(theme, window, l):
    film = 0.045 * (1 - l)
    a = l + film
    col = tuple((l * s + film * i) / a for s, i in zip(theme["surface"], theme["primary"]))
    return over(col, a, window)


def pictures(paths):
    from PIL import Image
    out = {"black": [(0.0, 0.0, 0.0)]}
    for p in paths:
        im = Image.open(p).convert("RGB").resize((48, 32))
        out[Path(p).stem] = [tuple(v / 255 for v in px) for px in im.get_flattened_data()] if hasattr(im, "get_flattened_data") \
            else [tuple(v / 255 for v in px) for px in im.getdata()]
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("pictures", nargs="*", default=sorted(str(p) for p in FIXTURES.glob("*.jpg")))
    ap.add_argument("--json")
    args = ap.parse_args()
    raw = subprocess.run(["bun", "scripts/light-tint-sweep-tokens.ts", "../Resources/ghostty/themes"], cwd=ROOT / "webviews",
                         check=True, capture_output=True, text=True).stdout
    themes = [t for t in json.loads(raw) if not t["isDark"]]
    pics = pictures(args.pictures)
    rows, failing = [], []
    for t in themes:
        l = lift(t)
        worst = {"secondary_card": 99.0, "tertiary_card": 99.0, "secondary_window": 99.0, "tertiary_window": 99.0}
        for px in pics.values():
            for p in px:
                w = over(t["surface"], t["tint"], p)
                c = card(t, w, l)
                for ink in ("secondary", "tertiary"):
                    worst[f"{ink}_card"] = min(worst[f"{ink}_card"], contrast(t[ink], c))
                    worst[f"{ink}_window"] = min(worst[f"{ink}_window"], contrast(t[ink], w))
        rows.append({"theme": t["name"], "tint": round(t["tint"], 3), "lift": round(l, 3), **{k: round(v, 2) for k, v in worst.items()}})
        if worst["secondary_card"] < 4.5 or worst["tertiary_card"] < 3.0:
            failing.append(t["name"])
    if args.json:
        Path(args.json).write_text(json.dumps(rows, indent=1))
    print(f"{len(themes)} light themes x {len(pics)} pictures; card lift {min(r['lift'] for r in rows):.2f}-{max(r['lift'] for r in rows):.2f}")
    for k in ("secondary_card", "tertiary_card", "secondary_window", "tertiary_window"):
        vals = sorted(r[k] for r in rows)
        print(f"  {k:17} worst {vals[0]:.2f}  median {vals[len(vals) // 2]:.2f}")
    if failing:
        print("below 4.5:1 / 3:1 on a card:", ", ".join(failing))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
