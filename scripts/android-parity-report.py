#!/usr/bin/env python3
"""Build a portable review from paired simulator and emulator captures."""

from __future__ import annotations

import argparse
import base64
import collections
from concurrent.futures import ThreadPoolExecutor
import datetime
import hashlib
import json
import math
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DOCS = ROOT / "docs/android-parity"
PLATFORMS = {"ios": "iOS", "android": "Android"}
TEMPLATE_DATA = '<script type="application/json" id="manifest">{}</script>'
TEMPLATE_MEDIA = "<!-- CAPTURE_BYTES -->"
# Limit both HTML text node size and the size of a single decode, even for videos.
RAW_CHUNK = 96 * 1024
PAGE_SIZE = 48
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")
_CONTRACT_ID_RE = re.compile(r"[A-Z]+-\d+")
_KEY_PARTS_RE = re.compile(r"(.+)-(dark|light|system)(?:-(.+))?")
_SHA256_RE = re.compile(r"[0-9a-f]{64}")
_SAFE_KEY_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
_VARIANT_RE = re.compile(r"[a-z0-9][a-z0-9-]*")
# Screen keys are exact launch arguments. Never substitute a related screen.
SCENES = json.loads((ROOT / "cmux-next-android/parity/scenes.json").read_text())
_SCENES_SET = frozenset(SCENES)
_SCENE_RANK = {route: idx for idx, route in enumerate(SCENES)}
if not SCENES or len(_SCENES_SET) != len(SCENES) or not all(
    re.fullmatch(r"[a-z][a-z0-9-]{0,65}", route) for route in SCENES
):
    raise ValueError("Expected unique routes accepted by demoScene in Navigation.kt")


# Navigation aids for the matrix. A related screenshot alone proves no behavior.
# Use the longest complete prefix, e.g. agent-list-empty belongs to agent-list.
AREAS = {
    "LA-01": "launch loading", "LA-03": "welcome", "LA-04": "email", "LA-05": "setup teams create-team finale",
    "LA-06": "permissions notifications", "LA-07": "pair", "LA-08": "search", "LA-09": "sidebar",
    "WS-01": "workspaces workspace-error",
    "WS-04": "workspaces-offline-start workspaces-offline-starting workspaces-offline-refused workspaces-offline-unreachable workspaces-offline-busy",
    "WS-05": "workspace", "WS-06": "overview", "WS-07": "tabs",
    "WS-11": "new-tab", "WS-12": "panes", "WS-13": "workspace-new", "WS-14": "group",
    "TE-01": "terminal-loading terminal-error terminal-offline terminal-connecting terminal-refused terminal-disconnected terminal-closed",
    "TE-02": "terminal", "TE-05": "terminal-keys terminal-keybar", "TE-06": "terminal-joystick",
    "TE-08": "terminal-find terminal-files terminal-links", "TE-09": "terminal-chat",
    "AC-01": "agent-list", "AC-02": "agent-new agent-picker", "AC-03": "agent",
    "AC-04": "agent-tools", "AC-05": "agent-permission", "AC-07": "agent-find",
    "AC-09": "agent-subagent", "AC-10": "agent-voice",
    "CH-01": "chief-menu chief-macs chief-home", "CH-02": "chief", "CH-03": "chief-compose",
    "CH-04": "chief-markdown chief-streaming chief-failed chief-turn-failed", "CH-05": "chief-question chief-consent chief-skills",
    "CH-06": "chief-computer", "CH-07": "chief-media", "CH-08": "chief-cloud chief-machines",
    "CH-09": "chief-automations chief-github", "CH-10": "chief-call",
    "FE-01": "feed", "FE-02": "feed-ask feed-permission feed-finished feed-errors",
    "FE-03": "feed-reply feed-new feed-menu", "AR-01": "feed-artifacts",
    "AR-02": "feed-artifacts-preview feed-artifacts-code feed-artifacts-image feed-artifacts-markdown",
    "AR-03": "feed-artifacts-upload", "DI-01": "feed-diff",
    "BR-01": "browser", "BR-02": "browser-find", "BR-03": "stream-browser",
    "SI-01": "simulator", "SH-01": "screen-sharing",
    "SE-01": "settings", "SE-02": "settings-account", "SE-03": "appearance settings-accent",
    "SE-04": "settings-browser", "SE-05": "settings-terminal settings-sizing settings-key-bar",
    "SE-06": "settings-devices settings-transport", "SE-07": "settings-calls",
    "SE-08": "settings-folder-access",
    "SE-09": "settings-developer settings-switches settings-perf settings-timeline settings-events settings-internal",
    "SE-10": "settings-help settings-about settings-acknowledgements", "SE-11": "settings-billing onboarding-plans",
}


_AREA_PREFIXES: tuple[tuple[str, str, str], ...] = tuple(
    sorted(
        (
            (prefix, prefix + "-", code)
            for code, prefixes in AREAS.items()
            for prefix in prefixes.split()
        ),
        key=lambda item: (len(item[0]), item[2]),
        reverse=True,
    )
)


def related_contract(route: str) -> str | None:
    for prefix, prefix_dash, code in _AREA_PREFIXES:
        if route == prefix or route.startswith(prefix_dash):
            return code
    return None


def contracts(path: Path) -> tuple[list[dict], str]:
    """Read the ID and gesture tables straight from the review contract."""
    rows = []
    seen = set()
    flows = collections.defaultdict(list)
    section = ""
    gestures = 0
    variants = []
    for line in path.read_text().splitlines():
        if line.startswith("## "):
            section = line[3:].strip()
            continue
        if section.startswith("Variant matrix") and line.strip():
            variants.append(line.strip())
        if not line.startswith("|"):
            continue
        cells = [cell.strip().replace("`", "") for cell in line.strip("| ").split("|")]
        if section.startswith("FlowSuite") and len(cells) == 3 and _CONTRACT_ID_RE.fullmatch(cells[1]):
            flows[cells[1]].append(f"{cells[0]} · {cells[2]}")
            continue
        if section.startswith("Gesture and accessibility") and len(cells) == 4:
            if cells[0] == "Gesture family" or cells[0].startswith("-"):
                continue
            gestures += 1
            cells.insert(0, f"Gesture {gestures:02}")
        elif not _CONTRACT_ID_RE.fullmatch(cells[0]):
            continue
        if len(cells) < 5 or cells[0] in seen:
            raise ValueError(f"Invalid or duplicate matrix entry {cells[0]}")
        key, title, requirement, source, status = cells[:5]
        seen.add(key)
        rows.append(dict(id=key, title=title, requirement=requirement, source=source,
                         section=section, status=status, detail=" · ".join(cells[5:])))
    if not rows:
        raise ValueError("No matrix contracts found")
    for row in rows:
        row["flows"] = flows.get(row["id"], [])
    return rows, " ".join(variants)


def _exif_orientation(data: memoryview) -> int:
    endian = {b"II": "<", b"MM": ">"}.get(bytes(data[:2]))
    if not endian or len(data) < 8:
        return 1
    magic, pos = struct.unpack_from(endian + "HI", data, 2)
    if magic != 42 or pos + 2 > len(data):
        return 1
    count, = struct.unpack_from(endian + "H", data, pos)
    for index in range(count):
        item = pos + 2 + index * 12
        if item + 12 > len(data):
            break
        tag, field_type, size, value = struct.unpack_from(endian + "HHIH", data, item)
        if tag == 0x112 and field_type == 3 and size == 1 and 1 <= value <= 8:
            return value
    return 1


def png_orientation(raw: bytes) -> int:
    """iOS can store landscape captures as portrait pixels with a TIFF orientation."""
    offset = 8
    raw_len = len(raw)
    mv = memoryview(raw)
    while offset + 12 <= raw_len:
        length, kind = struct.unpack_from(">I4s", raw, offset)
        if kind == b"eXIf":
            return _exif_orientation(mv[offset + 8:offset + 8 + length])
        offset += length + 12
    return 1


def inspect_media(raw: bytes, suffix: str) -> dict:
    """Reject empty, truncated or mislabeled media before reporting coverage."""
    raw_len = len(raw)
    if suffix == ".png" and raw.startswith(b"\x89PNG\r\n\x1a\n"):
        mv = memoryview(raw)
        offset = 8
        width = height = 0
        seen_image = False
        orientation = 1
        seen_exif = False
        while offset + 12 <= raw_len:
            length, kind = struct.unpack_from(">I4s", raw, offset)
            end = offset + 8 + length
            if end + 4 > raw_len or zlib.crc32(mv[offset + 4:end]) != int.from_bytes(mv[end:end + 4], "big"):
                break
            if kind == b"IHDR" and length == 13 and offset == 8:
                width, height = struct.unpack_from(">II", raw, offset + 8)
            elif kind == b"IDAT" and length:
                seen_image = True
            elif kind == b"eXIf" and not seen_exif:
                seen_exif = True
                orientation = _exif_orientation(mv[offset + 8:end])
            elif kind == b"IEND" and width and height and seen_image and end + 4 == raw_len:
                if orientation in (5, 6, 7, 8):
                    width, height = height, width
                return dict(mime="image/png", width=width, height=height)
            offset = end + 4
    if suffix in {".mp4", ".mov", ".m4v"}:
        offset = 0
        boxes = set()
        while offset + 8 <= raw_len:
            length, kind = struct.unpack_from(">I4s", raw, offset)
            if length == 1 and offset + 16 <= raw_len:
                length, = struct.unpack_from(">Q", raw, offset + 8)
            if length == 0:
                length = raw_len - offset
            if length < 8 or offset + length > raw_len:
                break
            if kind == b"moov" and raw.find(b"vide", offset, offset + length) < 0:
                break
            if length > 8:
                boxes.add(kind)
            offset += length
        if offset == raw_len and {b"mdat", b"moov", b"ftyp"} <= boxes:
            return dict(mime="video/quicktime" if suffix == ".mov" else "video/mp4")
    raise ValueError(f"Unreadable or unsupported {suffix} recording or screenshot")


def key_parts(key: str) -> tuple[str, str, str]:
    match = _KEY_PARTS_RE.fullmatch(key)
    if match:
        return match[1], match[2], match[3] or ""
    return key, "", ""


def video_duration(path: Path) -> float:
    """Check the video track itself, since an audio track can run longer."""
    try:
        result = subprocess.run([
            "ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-select_streams", "v:0",
            "-show_entries", "stream=duration", "-of", "csv=p=0", str(path.resolve()),
        ], check=True, capture_output=True, timeout=30)
        seconds = float(result.stdout.strip())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise ValueError(f"Cannot check video duration for {path.name} with ffprobe") from error
    if not math.isfinite(seconds) or seconds <= 0:
        raise ValueError(f"Invalid video duration for {path.name}")
    return seconds


def merge_timeline(path: Path, annotations: dict, hashes: dict) -> dict:
    """Import capture intervals only. A sidecar cannot grant a review pass."""
    raw = path.read_bytes()
    timeline = json.loads(raw)
    entries, stamps = timeline.get("evidence"), timeline.get("sha256")
    if not isinstance(entries, dict) or not entries or not isinstance(stamps, dict):
        raise ValueError(f"Expected timeline evidence and SHA-256 digests in {path.name}")
    notes = annotations.setdefault("evidence", {})
    batch = None
    expected = {}
    for key, entry in entries.items():
        clip = entry.get("recording") if isinstance(entry, dict) else None
        if not isinstance(clip, dict) or not isinstance(clip.get("key"), str):
            raise ValueError(f"Missing recording key in {path.name}")
        platforms = set(clip) - {"key"}
        if len(platforms) != 1 or not platforms <= PLATFORMS.keys():
            raise ValueError(f"Expected exactly one platform in {path.name}")
        platform = platforms.pop()
        tour = clip["key"]
        if batch is not None and batch != (platform, tour):
            raise ValueError(f"Mixed recordings in {path.name}")
        batch = platform, tour
        for name in (f"{key}.png", f"{tour}.mp4"):
            digest = stamps.get(name)
            if not isinstance(digest, str) or not _SHA256_RE.fullmatch(digest):
                raise ValueError(f"Missing or invalid SHA-256 for {name} in {path.name}")
            expected[platform, name] = digest
        review = notes.setdefault(key, {})
        recording = review.setdefault("recording", {})
        if review.get("status") == "pass" and any(field not in recording for field in clip):
            raise ValueError(f"{key} needs explicit review of the recording intervals in {path.name}")
        if any(field in recording and recording[field] != value for field, value in clip.items()):
            raise ValueError(f"Conflicting recording intervals for {key} in {path.name}")
        recording.update(clip)
    label = f"{PLATFORMS[platform]} timeline · {path.name}"
    if label in hashes:
        raise ValueError(f"Duplicate {label}")
    hashes[label] = hashlib.sha256(raw).hexdigest()
    return expected


def discover(roots: dict[str, Path], annotations: dict, root: Path) -> tuple[list[dict], dict]:
    files: dict[str, dict] = collections.defaultdict(dict)
    media = {}
    repeats = collections.defaultdict(list)
    notes = annotations.get("evidence", {})

    def add(key: str, platform: str, kind: str, path: Path, allowed_resolved: Path) -> None:
        if not _SAFE_KEY_RE.fullmatch(key):
            raise ValueError(f"Use a safe scene name for {path.name}")
        pair = files[key].setdefault(platform, {})
        if kind in pair:
            raise ValueError(f"Duplicate {platform} {kind} for {key}")
        try:
            st = os.lstat(path)
        except OSError:
            raise ValueError(f"Expected a local capture file for {key}") from None
        if not stat.S_ISREG(st.st_mode) or not path.resolve().is_relative_to(allowed_resolved):
            raise ValueError(f"Expected a local capture file for {key}")
        raw = path.read_bytes()
        digest = hashlib.sha256(raw).hexdigest()
        try:
            item = inspect_media(raw, path.suffix.lower())
        except ValueError as error:
            raise ValueError(f"{platform}/{path.name} · {error}") from error
        if not item["mime"].startswith(kind + "/"):
            raise ValueError(f"Wrong capture type for {platform}/{key}")
        media.setdefault(digest, path)
        repeats[digest].append(f"{platform}/{key}")
        pair[kind] = dict(item, hash=digest, file=path.name, size=len(raw))

    for platform, folder in roots.items():
        folder_resolved = folder.resolve()
        for name, kind, extensions in [("screens", "image", {".png"}),
                                       ("videos", "video", {".mp4", ".mov", ".m4v"})]:
            directory = folder / name
            try:
                scanned = sorted(os.scandir(directory), key=lambda e: e.name)
            except FileNotFoundError:
                continue
            for entry in scanned:
                ename = entry.name
                if ename.startswith("."):
                    continue
                path = Path(entry.path)
                if path.suffix.lower() not in extensions:
                    continue
                add(path.stem, platform, kind, path, folder_resolved)
    root_resolved = root.resolve()
    for key, review in notes.items():
        for platform in PLATFORMS:
            for kind in ("image", "video"):
                override = review.get(platform, {}).get(kind)
                if override:
                    if (not isinstance(override, str) or Path(override).is_absolute()
                            or ".." in Path(override).parts or "://" in override):
                        raise ValueError(f"Expected a local capture file for {key}")
                    add(key, platform, kind, root / override, root_resolved)

    expected = {f"{route}-{mode}" for route in SCENES for mode in ("dark", "light")}
    expected.update(annotations.get("expected", []))
    # Track planned device and accessibility passes, including any cases where
    # both captures failed. Do not infer a complete cross-product from a filename.
    for variant, routes in annotations.get("variants", {}).items():
        if not _VARIANT_RE.fullmatch(variant):
            raise ValueError("Use a lowercase identifier for each variant")
        selected = SCENES if routes == "*" else routes
        if not isinstance(selected, list) or not _SCENES_SET.issuperset(selected):
            raise ValueError(f"Unknown scene in {variant} variant")
        expected.update(f"{route}-{mode}-{variant}" for route in selected for mode in ("dark", "light"))
    for key in files:
        route, mode, variant = key_parts(key)
        if mode in ("dark", "light") and any("image" in asset for asset in files[key].values()):
            for theme in ("dark", "light"):
                expected.add(f"{route}-{theme}" + (f"-{variant}" if variant else ""))

    # A tour is one physical recording with a separate interval per comparison.
    # Resolve only real files, never a chain of references to other comparisons.
    intervals = {}
    referenced = collections.defaultdict(set)
    durations: dict[str, float] = {}

    # Pre-probe unique referenced video durations in parallel when >= 2 videos need ffprobe.
    needed_video_digests: list[str] = []
    seen_video_digests: set[str] = set()
    for key, review in notes.items():
        clip = review.get("recording")
        if not isinstance(clip, dict) or not isinstance(clip.get("key"), str):
            continue
        tour = clip["key"]
        for platform in PLATFORMS:
            if platform not in clip:
                continue
            video = files.get(tour, {}).get(platform, {}).get("video")
            if video:
                d = video["hash"]
                if d not in seen_video_digests:
                    seen_video_digests.add(d)
                    needed_video_digests.append(d)
    if len(needed_video_digests) >= 2:
        def _try_duration(path: Path) -> float | None:
            try:
                return video_duration(path)
            except ValueError:
                return None

        with ThreadPoolExecutor(max_workers=min(8, len(needed_video_digests))) as pool:
            futs = [(d, pool.submit(_try_duration, media[d])) for d in needed_video_digests]
            for d, fut in futs:
                val = fut.result()
                if val is not None:
                    durations[d] = val

    for key, review in notes.items():
        if type(review.get("interaction", False)) is not bool:
            raise ValueError(f"{key} needs a boolean interaction flag")
        if "recording" not in review:
            continue
        clip = review["recording"]
        if (not isinstance(clip, dict) or not isinstance(clip.get("key"), str)
                or not set(clip) <= {"key", *PLATFORMS} or len(clip) < 2):
            raise ValueError(f"{key} needs a recording key and platform time ranges")
        tour = clip["key"]
        _, mode, variant = key_parts(key)
        if not mode or key_parts(tour)[1:] != (mode, variant):
            raise ValueError(f"{key} and recording {tour} must use the same theme and variant")
        for platform in PLATFORMS:
            if platform not in clip:
                if tour == key and "video" in files.get(key, {}).get(platform, {}):
                    raise ValueError(f"{key} needs a {platform} time range")
                continue
            if tour != key and "video" in files.get(key, {}).get(platform, {}):
                raise ValueError(f"{key} has both a direct and a referenced {platform} video")
            video = files.get(tour, {}).get(platform, {}).get("video")
            if not video:
                raise ValueError(f"Missing {platform} video for recording {tour}")
            digest = video["hash"]
            if digest not in durations:
                durations[digest] = video_duration(media[digest])
            span = clip[platform]
            if (not isinstance(span, list) or len(span) != 2
                    or not all(type(n) in (float, int) for n in span)
                    or not 0 <= span[0] < span[1] <= durations[digest]):
                raise ValueError(f"Invalid {platform} time range for {key} in {tour}")
            referenced[tour].add(platform)
        intervals[key] = clip

    rows = []
    for key in sorted(files.keys() | notes.keys() | expected):
        if not _SAFE_KEY_RE.fullmatch(key):
            raise ValueError("Invalid capture key")
        route, mode, variant = key_parts(key)
        captures = files.get(key, {})
        if (key in referenced and key not in expected and key not in notes
                and captures.keys() <= referenced[key]
                and not any("image" in side for side in captures.values())):
            continue
        clip = intervals.get(key)
        if clip:
            captures = {platform: dict(side) for platform, side in captures.items()}
            for platform in PLATFORMS:
                if platform in clip:
                    captures.setdefault(platform, {})["video"] = files[clip["key"]][platform]["video"]
        review = notes.get(key, {})
        warnings = []
        hashes = {}
        for platform, assets in captures.items():
            for kind, asset in assets.items():
                digest = asset["hash"]
                hashes[f"{platform}.{kind}"] = digest
                reason = annotations.get("flagged", {}).get(digest)
                if reason:
                    warnings.append(f"{PLATFORMS[platform]} · {reason}")
                matches = repeats[digest]
                if len(matches) > 1:
                    # A repeated error screen can occur on every route. Keep
                    # one example per warning instead of N copies of N names.
                    source = clip["key"] if clip and platform in clip and kind == "video" else key
                    other = matches[1] if matches[0] == f"{platform}/{source}" else matches[0]
                    count = f" and {len(matches) - 2} more" if len(matches) > 2 else ""
                    warnings.append(f"{PLATFORMS[platform]} {kind} is identical to {other}{count}.")
        paired = [kind for kind in ("image", "video") if all(
            kind in captures.get(platform, {}) for platform in PLATFORMS)]
        status = "paired" if paired else "partial" if captures else "missing"
        if review.get("status") == "fail":
            status = "failed"
        elif warnings:
            status = "flagged"
        elif review.get("status") == "pass":
            has_video = any("video" in side for side in captures.values())
            if (has_video or review.get("interaction")) and set(paired) != {"image", "video"}:
                raise ValueError(f"{key} needs paired screenshots and videos for a reviewed interaction")
            if ("image" not in paired or review.get("hashes") != hashes or not review.get("test", "").strip()
                    or not review.get("notes", "").strip()):
                raise ValueError(f"{key} needs paired captures, matching hashes, review notes and a behavior test to pass")
            status = "verified"
        rows.append(dict(key=key, route=route, mode=mode, variant=variant,
                         media=captures, warnings=warnings, status=status,
                         notes=review.get("notes", ""), test=review.get("test", ""),
                         recording=clip, interaction=review.get("interaction", False),
                         contracts=review.get("contracts", [])))

    scene_count = len(SCENES)

    def order(row: dict) -> tuple:
        route = row["route"]
        rank = _SCENE_RANK.get(route, scene_count)
        return (not row["media"], not all(platform in row["media"] for platform in PLATFORMS),
                rank, route, row["variant"], row["mode"])
    return sorted(rows, key=order), media


def compact_image(raw: bytes, encoder: str, cache: Path | None) -> bytes:
    """Keep the original if 8-bit WebP cannot reproduce its native samples."""
    if raw[24] > 8 or max(struct.unpack_from(">II", raw, 16)) > 16383:
        return raw
    oriented = png_orientation(raw) != 1
    if oriented:
        # cwebp drops the orientation, even with lossless pixels. Keep the
        # original PNG if ImageMagick cannot apply the rotation before encoding.
        magick = shutil.which("magick")
        if magick is None:
            return raw
        encoder = magick
    if cache is not None:
        cache.mkdir(exist_ok=True, parents=True)
        prefix = "oriented-m3" if oriented else "lossless-m3"
        key = cache / f"{prefix}-{hashlib.sha256(raw).hexdigest()}"
        if key.is_file() and not key.is_symlink():
            contents = key.read_bytes()
            if contents == b"keep-png":
                return raw
            checksum, payload = contents[:32], contents[32:]
            if (hashlib.sha256(payload).digest() == checksum and payload[:4] == b"RIFF"
                    and payload[8:12] == b"WEBP" and b"VP8L" in payload):
                return payload
    # Preserve the ICC profile and RGB values under fully transparent pixels.
    if Path(encoder).name == "cwebp":
        args = ["-quiet", "-lossless", "-exact", "-m", "3", "-metadata", "icc", "-o", "-", "--", "-"]
    else:
        args = ["png:-", "-auto-orient", "-define", "webp:lossless=true", "-define", "webp:exact=true",
                "-define", "webp:method=3", "webp:-"]
    converted = subprocess.run([encoder, *args], input=raw, stdout=subprocess.PIPE, check=True).stdout
    if not converted.startswith(b"RIFF") or converted[8:12] != b"WEBP" or b"VP8L" not in converted:
        raise ValueError("Expected a lossless WebP from the selected encoder")
    smaller = len(converted) < len(raw)
    if cache is not None:
        with tempfile.TemporaryDirectory(dir=cache) as staging:
            pending = Path(staging) / "encoded"
            pending.write_bytes(hashlib.sha256(converted).digest() + converted if smaller else b"keep-png")
            pending.replace(key)
    return converted if smaller else raw


def write_asset(
    dest,
    digest: str,
    path: Path,
    encoder: str | None,
    cache: Path | None,
    *,
    precompacted: tuple[bytes, bool] | None = None,
) -> int:
    """Reference media by original digest. Chunk recordings before base64 encoding."""
    source = hashlib.sha256()
    size = 0
    chunks = 0
    convert = encoder and path.suffix.lower() == ".png"
    if precompacted is not None:
        image, was_compacted = precompacted
        if was_compacted:
            display = hashlib.sha256(image).hexdigest()
            dest.write(f'<meta id="webp-{digest}" content="{display}">\n')
        for index, pos in enumerate(range(0, len(image), RAW_CHUNK)):
            chunk = image[pos:pos + RAW_CHUNK]
            chunks += 1
            size += len(chunk)
            dest.write(f'<script type="application/octet-stream" id="asset-{digest}-{index}">')
            dest.write(base64.b64encode(chunk).decode("ascii"))
            dest.write("</script>\n")
        dest.write(f'<meta id="chunks-{digest}" content="{chunks}">\n')
        return size
    with path.open("rb") as stream:
        if convert:
            original = stream.read()
            source.update(original)
            image = compact_image(original, encoder, cache)
            if image is not original:
                display = hashlib.sha256(image).hexdigest()
                dest.write(f'<meta id="webp-{digest}" content="{display}">\n')
            pieces = (image[pos:pos + RAW_CHUNK] for pos in range(0, len(image), RAW_CHUNK))
        else:
            pieces = iter(lambda: stream.read(RAW_CHUNK), b"")
        for index, chunk in enumerate(pieces):
            if not convert:
                source.update(chunk)
            chunks += 1
            size += len(chunk)
            dest.write(f'<script type="application/octet-stream" id="asset-{digest}-{index}">')
            dest.write(base64.b64encode(chunk).decode("ascii"))
            dest.write("</script>\n")
    if source.hexdigest() != digest:
        raise ValueError(f"The capture changed during generation: {path.name}")
    dest.write(f'<meta id="chunks-{digest}" content="{chunks}">\n')
    return size


def inline_json(value: object) -> str:
    return json.dumps(value, separators=(",", ":")).replace("<", "\\u003c")


def read_verification(path: Path) -> tuple[list[dict], str]:
    """Keep author-supplied build and test results separate from coverage."""
    if not path.is_file():
        raise ValueError("--verification expects a local JSON file")
    raw = path.read_bytes()
    entries = json.loads(raw)
    if not isinstance(entries, list):
        raise ValueError("--verification expects an array of results")
    for index, entry in enumerate(entries, 1):
        if (not isinstance(entry, dict) or entry.keys() != {"title", "detail", "status"}
                or not all(isinstance(value, str) and value.strip() for value in entry.values())
                or entry["status"] not in {"pass", "fail", "pending"}):
            raise ValueError(f"Verification result {index} needs a title, detail and status (pass, fail or pending)")
    return entries, hashlib.sha256(raw).hexdigest()


def materialize(
    template: Path, output: Path, report: dict, media: dict[str, Path], *, compact=False, cache=None
) -> None:
    html = template.read_text()
    if html.count(TEMPLATE_DATA) != 1 or html.count(TEMPLATE_MEDIA) != 1:
        raise ValueError("Expected a fresh report template")
    if output.resolve() == template.resolve() or output.suffix.lower() != ".html":
        raise ValueError("Choose a separate .html file for the generated report")
    encoder = (shutil.which("cwebp") or shutil.which("magick")) if compact else None
    if compact and not encoder:
        raise ValueError("--compact requires cwebp or ImageMagick with WebP support")
    index = {key: value for key, value in report.items() if key not in {"rows", "matrix"}}
    index["pages"] = {key: (len(report[key]) + PAGE_SIZE - 1) // PAGE_SIZE
                      for key in ("rows", "matrix") if key in report}
    index["pageSize"] = PAGE_SIZE
    index["encoding"] = "Lossless WebP or PNG" if compact else "Original files"
    before, gallery = html.split(TEMPLATE_DATA)
    gallery, after = gallery.split(TEMPLATE_MEDIA)
    output.parent.mkdir(parents=True, exist_ok=True)
    # Leave the last verified file intact if interrupted or a capture changes.
    with tempfile.TemporaryDirectory(dir=output.parent) as staging:
        pending = Path(staging) / output.name
        with pending.open("w", encoding="utf-8") as dest:
            dest.write(before)
            dest.write(TEMPLATE_DATA.replace("{}", inline_json(index)))
            for key, count in index["pages"].items():
                for page in range(count):
                    group = report[key][page * PAGE_SIZE:(page + 1) * PAGE_SIZE]
                    dest.write(f'\n<script type="application/json" id="{key}-{page}">')
                    dest.write(inline_json(group))
                    dest.write("</script>")
            dest.write(gallery)
            # Pre-compact multiple PNG assets concurrently while preserving deterministic output order.
            ordered_digests: list[str] = []
            seen_digests: set[str] = set()
            for row in report["rows"]:
                for assets in row["media"].values():
                    for asset in assets.values():
                        digest = asset["hash"]
                        if digest not in seen_digests:
                            seen_digests.add(digest)
                            ordered_digests.append(digest)
                if len(seen_digests) == len(media):
                    break

            precompacted_map: dict[str, tuple[bytes, bool]] = {}
            if encoder:
                png_digests = [d for d in ordered_digests if media[d].suffix.lower() == ".png"]
                if len(png_digests) >= 2:
                    def _prep_png(d: str) -> tuple[bytes, bool]:
                        p = media[d]
                        original = p.read_bytes()
                        if hashlib.sha256(original).hexdigest() != d:
                            raise ValueError(f"The capture changed during generation: {p.name}")
                        img = compact_image(original, encoder, cache)
                        return img, img is not original

                    workers = min(8, os.cpu_count() or 4, len(png_digests))
                    with ThreadPoolExecutor(max_workers=workers) as pool:
                        futs = [(d, pool.submit(_prep_png, d)) for d in png_digests]
                        for d, fut in futs:
                            precompacted_map[d] = fut.result()

            size = 0
            written = 0
            # Start interacting with the first scene while later assets are parsing.
            for digest in ordered_digests:
                size += write_asset(
                    dest, digest, media[digest], encoder, cache,
                    precompacted=precompacted_map.get(digest),
                )
                written += 1
                if written % 100 == 0:
                    print(f"{written:,}/{len(media):,} assets · {size:,} bytes", flush=True)
            dest.write(after)
        pending.replace(output)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ios", type=Path, default=ROOT / "artifacts/ios-parity/evidence")
    parser.add_argument("--android", type=Path, default=ROOT / "artifacts/android-parity")
    parser.add_argument("--input", type=Path, help="Optional review JSON. Defaults to ANDROID/review.json")
    parser.add_argument("--verification", type=Path, metavar="FILE",
                        help="Local JSON array of build results, checks and limitations")
    parser.add_argument("--timeline", type=Path, action="extend", nargs="+", default=[],
                        help="One or more batch capture JSON files with intervals and SHA-256 digests")
    parser.add_argument("--matrix", type=Path, default=DOCS / "ios-parity-matrix.md")
    parser.add_argument("--template", type=Path, default=DOCS / "report.html")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--compact", action="store_true", help="Encode smaller lossless WebP display copies")
    parser.add_argument("--cache", type=Path, help="Reuse local WebP conversions by source digest")
    parser.add_argument("--apk", type=Path, help="Record the SHA-256 of the tested APK")
    parser.add_argument("--build")
    parser.add_argument("--branch")
    args = parser.parse_args()
    if args.cache and not args.compact:
        parser.error("--cache requires --compact")
    source = args.input or args.android / "review.json"
    annotations = json.loads(source.read_text()) if args.input or source.exists() else {}
    meta = {key: value for key, value in annotations.get("meta", {}).items()
            if key in {"branch", "build", "captured", "ios", "android"} and isinstance(value, str)}
    for name in ("branch", "build"):
        if getattr(args, name):
            meta[name] = getattr(args, name)
    meta["generated"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    matrix, variants = contracts(args.matrix)
    hashes = {"Matrix": hashlib.sha256(args.matrix.read_bytes()).hexdigest(),
              "Routes": hashlib.sha256((ROOT / "cmux-next-android/parity/scenes.json").read_bytes()).hexdigest()}
    verification = []
    if args.verification:
        verification, hashes["Verification"] = read_verification(args.verification)
    expected = {}
    for path in args.timeline:
        for item, digest in merge_timeline(path, annotations, hashes).items():
            if item in expected and expected[item] != digest:
                raise ValueError(f"Conflicting timeline hashes for {item[1]}")
            expected[item] = digest
    rows, media = discover(dict(ios=args.ios, android=args.android), annotations, source.parent)
    known = {item["id"] for item in matrix}
    for row in rows:
        related = related_contract(row["route"])
        if related in known and not row["contracts"]:
            row["contracts"] = [related]
        if not set(row["contracts"]).issubset(known):
            raise ValueError(f'Unknown matrix reference for {row["key"]}')
    if expected:
        observed = {(platform, asset["file"]): asset["hash"] for row in rows
                    for platform, side in row["media"].items() for asset in side.values()}
        for (platform, name), digest in expected.items():
            if observed.get((platform, name)) != digest:
                raise ValueError(f"Missing or stale {platform} timeline capture {name}")
    if source.exists():
        hashes["Review"] = hashlib.sha256(source.read_bytes()).hexdigest()
    if args.apk:
        with args.apk.open("rb") as apk:
            if _HAS_FILE_DIGEST:
                hashes["APK"] = hashlib.file_digest(apk, "sha256").hexdigest()
            else:
                apk_hash = hashlib.sha256()
                for chunk in iter(lambda: apk.read(1024 * 1024), b""):
                    apk_hash.update(chunk)
                hashes["APK"] = apk_hash.hexdigest()
    report = dict(meta=meta, matrix=matrix, variants=variants, rows=rows, hashes=hashes, verification=verification)
    materialize(args.template, args.output, report, media, compact=args.compact, cache=args.cache)
    print(f"{args.output} ({args.output.stat().st_size:,} bytes) · {len(matrix)} contracts")
    print(dict(collections.Counter(row["status"] for row in rows)))
    for platform in PLATFORMS:
        originals = {(kind, item["file"], item["hash"]) for row in rows
                     for kind, item in row["media"].get(platform, {}).items()}
        print(platform, dict(collections.Counter(kind for kind, _, _ in originals)))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as failure:
        sys.exit(str(failure))
