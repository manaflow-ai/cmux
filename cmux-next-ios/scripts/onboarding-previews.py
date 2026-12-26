#!/usr/bin/env python3
"""The onboarding intro's screenshots, one set per display (IntroShotLayout.swift).

  onboarding-previews.py import EVIDENCE...   write the image sets from OnboardingTourShotsUITests
                                              attachments (evidence.zip, or a directory of one); needs macOS `sips`
  onboarding-previews.py check                every layout x page x look is there, in its display's shape
"""
import json
import math
import re
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "CmuxMobileKit/Sources/CmuxMobileOnboarding"
CATALOG = MODULE / "Resources/Assets.xcassets"
PAGES = ("Terminal", "Agent", "Chief", "Browser")
LOOKS = ("light", "dark")
# The longer side in pixels: a preview is at most about 700 pt tall on a 2x iPad.
LONG_SIDE = 1400
NAME = re.compile(r"uistate~~tour~~(terminal|agent|chief|browser)-(\d+)x(\d+)~~(light|dark)")


def layouts(source=None):
    """[(family, width, height, suffix)] as IntroShotLayout.all declares them."""
    text = source if source is not None else (MODULE / "IntroShotLayout.swift").read_text()
    found = []
    for family, w, h, own in re.findall(r"IntroShotLayout\(\.(\w+), (\d+), (\d+)(, suffix: \"\")?\)", text):
        found.append((family, int(w), int(h), "" if own else f"-{family}-{w}x{h}"))
    return found


def image_size(path):
    """(width, height) of a JPEG, PNG or HEIC as it is shown, with no imaging library."""
    data = path.read_bytes()
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", data[16:24])
    if data[:2] == b"\xff\xd8":
        at = 2
        while at + 9 < len(data):
            marker, length = data[at + 1], struct.unpack(">H", data[at + 2:at + 4])[0]
            if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                h, w = struct.unpack(">HH", data[at + 5:at + 9])
                return w, h
            at += 2 + length
    if data[4:8] == b"ftyp":
        # The whole image's `ispe` is the largest: a tiled HEIC also lists its tiles'.
        sizes = [struct.unpack(">II", data[m.end() + 4:m.end() + 12]) for m in re.finditer(b"ispe", data)]
        if sizes:
            w, h = max(sizes, key=lambda s: s[0] * s[1])
            # `irot`: quarter turns applied when it is shown.
            turn = data.find(b"irot")
            return (h, w) if turn >= 0 and data[turn + 4] & 1 else (w, h)
    raise ValueError(f"{path}: not a JPEG, PNG or HEIC")


def check(catalog=CATALOG, wanted=None):
    """What is missing or in another shape, as sentences."""
    problems = []
    for _, w, h, suffix in wanted if wanted is not None else layouts():
        for page in PAGES:
            folder = catalog / f"OnboardingTour{page}{suffix}.imageset"
            try:
                images = json.loads((folder / "Contents.json").read_text())["images"]
            except FileNotFoundError:
                problems.append(f"{folder.name}: missing")
                continue
            looks = {"dark" if i.get("appearances") else "light": i.get("filename") for i in images}
            for look in LOOKS:
                if not looks.get(look) or not (folder / looks[look]).exists():
                    problems.append(f"{folder.name}: no {look} picture")
                    continue
                pw, ph = image_size(folder / looks[look])
                if abs(math.log((pw / ph) / (w / h))) > 0.01:
                    problems.append(f"{folder.name}/{looks[look]}: {pw}x{ph} is not the shape of a {w}x{h} display")
    return problems


def attachments(source):
    """[(attachment name, file)] of a test run's exported attachments under source."""
    for manifest in sorted(source.rglob("manifest.json")):
        try:
            tests = json.loads(manifest.read_text())
        except ValueError:
            continue
        for test in tests if isinstance(tests, list) else []:
            for item in test.get("attachments", []):
                yield item.get("suggestedHumanReadableName", ""), manifest.parent / item["exportedFileName"]


def import_from(sources):
    known = {(w, h): (family, suffix) for family, w, h, suffix in layouts()}
    wrote = 0
    for source in map(Path, sources):
        with tempfile.TemporaryDirectory() as tmp:
            if source.is_file():
                with zipfile.ZipFile(source) as z:
                    z.extractall(tmp)
                source = Path(tmp)
            for name, file in attachments(source):
                m = NAME.match(name)
                if not m:
                    continue
                page, w, h, look = m[1].capitalize(), int(m[2]), int(m[3]), m[4]
                if (w, h) not in known:
                    print(f"skipped {name}: no {w}x{h} layout in IntroShotLayout.swift", file=sys.stderr)
                    continue
                family, suffix = known[(w, h)]
                if page == "Terminal" and not suffix:
                    continue  # a real Codex session, not a capture of this suite (OnboardingTourShotsUITests)
                folder = CATALOG / f"OnboardingTour{page}{suffix}.imageset"
                folder.mkdir(exist_ok=True)
                out = f"{page.lower()}-{look}.heic"
                # A turned display's picture carries its turn as an orientation tag. A BMP has none, so
                # sips turns the pixels, and the catalog's picture is upright to every reader.
                upright = Path(tmp) / "upright.bmp"
                subprocess.run(["sips", "-s", "format", "bmp", str(file), "--out", str(upright)],
                               check=True, stdout=subprocess.DEVNULL)
                subprocess.run(["sips", "-Z", str(LONG_SIDE), "-s", "format", "heic", "-s", "formatOptions", "60",
                                str(upright), "--out", str(folder / out)], check=True, stdout=subprocess.DEVNULL)
                # An iPad's pictures ship to iPads only, an iPhone's to iPhones only (app thinning).
                idiom = "ipad" if family == "pad" else "iphone"
                images = [{"filename": f"{page.lower()}-light.heic", "idiom": idiom},
                          {"appearances": [{"appearance": "luminosity", "value": "dark"}],
                           "filename": f"{page.lower()}-dark.heic", "idiom": idiom}]
                for old in folder.glob("*.jpg"):
                    old.unlink()
                (folder / "Contents.json").write_text(json.dumps(
                    {"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")
                wrote += 1
    print(f"wrote {wrote} pictures")
    return 0 if wrote else 1


def main(argv):
    if argv[:1] == ["import"] and len(argv) > 1:
        return import_from(argv[1:])
    if argv == ["check"]:
        problems = check()
        print("\n".join(problems) or "every display has its previews")
        return 1 if problems else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
