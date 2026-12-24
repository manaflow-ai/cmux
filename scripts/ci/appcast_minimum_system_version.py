#!/usr/bin/env python3
"""Keep Sparkle from offering a build to a macOS it cannot run on.

cmux-next requires macOS 14 (26 before 2026-10-13), like the legacy app. Sparkle
filters appcast items by `sparkle:minimumSystemVersion`, which
generate_appcast copies from the bundle's `LSMinimumSystemVersion`. If either
link is missing, macOS 14/15 users would download an update that cannot
launch. This tool makes both links explicit and fail closed:

  floor <app>
      Print the bundle's LSMinimumSystemVersion. Fails when it is missing or
      lower than the deployment target (`minos`) of the main executable or of
      Contents/Frameworks/CmuxNextApp.framework, where cmux-next's code is
      behind a stub executable (CMUX-629): its target is the package's.

  enforce <appcast> --archive <dmg-name> --minimum <version>
      The item(s) whose enclosure is <dmg-name> must carry
      `<sparkle:minimumSystemVersion>` equal to <version>. A missing element
      is inserted; a different value is an error.

  append-legacy <appcast> --item-file <xml> --floor <version>
      Append a pinned legacy `<item>` (minimumSystemVersion below <floor>)
      so macOS versions under the floor are offered that build instead of
      nothing. Skipped when an item with the same sparkle:version exists.

The EdDSA signatures cover the archives, not the feed XML, so editing the
feed does not invalidate them (the release scripts already rewrite it).
"""

from __future__ import annotations

import argparse
import plistlib
import re
import struct
import subprocess
import sys
import urllib.parse
from pathlib import Path

ITEM_RE = re.compile(r"<item>.*?</item>", re.S)
MIN_RE = re.compile(r"<sparkle:minimumSystemVersion>\s*([^<]*?)\s*</sparkle:minimumSystemVersion>")
VERSION_RE = re.compile(r"<sparkle:version>\s*([^<]*?)\s*</sparkle:version>")
DELTAS_RE = re.compile(r"<sparkle:deltas>.*?</sparkle:deltas>", re.S)


APP_CODE_FRAMEWORK_BINARY = "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp"


class FloorError(Exception):
    pass


def parse_version(text: str) -> tuple[int, int, int]:
    parts = text.strip().split(".")
    if not 1 <= len(parts) <= 3 or not all(p.isdigit() for p in parts):
        raise FloorError(f"not a macOS version: {text!r}")
    numbers = [int(p) for p in parts] + [0] * (3 - len(parts))
    return numbers[0], numbers[1], numbers[2]


_DEFAULT_SUBPROCESS_RUN = subprocess.run
_MAX_MACHO_LOAD_CMDS = 16 * 1024 * 1024


def _format_macho_version(packed: int) -> str:
    major = (packed >> 16) & 0xFFFF
    minor = (packed >> 8) & 0xFF
    patch = packed & 0xFF
    return f"{major}.{minor}" if patch == 0 else f"{major}.{minor}.{patch}"


def _macho_slice_minos(fh, offset: int) -> list[str] | None:
    """Read all LC_BUILD_VERSION minos strings from one Mach-O slice at `offset`, or None on unknown format."""
    fh.seek(offset)
    hdr = fh.read(32)
    if len(hdr) < 28:
        return None
    magic = hdr[:4]
    if magic == b"\xcf\xfa\xed\xfe":
        endian, hdr_size = "<", 32
    elif magic == b"\xfe\xed\xfa\xcf":
        endian, hdr_size = ">", 32
    elif magic == b"\xce\xfa\xed\xfe":
        endian, hdr_size = "<", 28
    elif magic == b"\xfe\xed\xfa\xce":
        endian, hdr_size = ">", 28
    else:
        return None
    if len(hdr) < hdr_size:
        return None
    _cputype, _cpusubtype, _filetype, ncmds, sizeofcmds = struct.unpack_from(endian + "IIIII", hdr, 4)
    if sizeofcmds > _MAX_MACHO_LOAD_CMDS:
        return None
    fh.seek(offset + hdr_size)
    buf = fh.read(sizeofcmds)
    if len(buf) < sizeofcmds:
        return None
    found: list[str] = []
    pos = 0
    for _ in range(ncmds):
        if pos + 8 > sizeofcmds:
            return None
        cmd, cmdsize = struct.unpack_from(endian + "II", buf, pos)
        if cmdsize < 8 or pos + cmdsize > sizeofcmds:
            return None
        if cmd == 0x32 and cmdsize >= 24:  # LC_BUILD_VERSION
            _platform, minos = struct.unpack_from(endian + "II", buf, pos + 8)
            found.append(_format_macho_version(minos))
        pos += cmdsize
    return found


def _macho_minos_fast(executable: Path) -> list[str] | None:
    """Parse LC_BUILD_VERSION minos directly from thin/fat Mach-O headers (0 forks), or None to fall back to otool."""
    try:
        with open(executable, "rb") as fh:
            head = fh.read(8)
            if len(head) < 8:
                return None
            magic_be = struct.unpack(">I", head[:4])[0]
            if magic_be in (0xCAFEBABE, 0xCAFEBABF):
                count = struct.unpack(">I", head[4:8])[0]
                if count == 0 or count > 32:
                    return None
                stride = 32 if magic_be == 0xCAFEBABF else 20
                fat_buf = fh.read(count * stride)
                if len(fat_buf) < count * stride:
                    return None
                offsets = []
                for i in range(count):
                    if magic_be == 0xCAFEBABF:
                        _ct, _cst, off, _sz, _al, _res = struct.unpack_from(">IIQQII", fat_buf, i * stride)
                    else:
                        _ct, _cst, off, _sz, _al = struct.unpack_from(">IIIII", fat_buf, i * stride)
                    offsets.append(off)
                found: list[str] = []
                for off in offsets:
                    slice_minos = _macho_slice_minos(fh, off)
                    if slice_minos is None:
                        return None
                    found.extend(slice_minos)
                return found
            return _macho_slice_minos(fh, 0)
    except OSError:
        return None


def executable_minos(executable: Path) -> list[str]:
    """Deployment targets of every slice (LC_BUILD_VERSION minos)."""
    if subprocess.run is _DEFAULT_SUBPROCESS_RUN:
        fast = _macho_minos_fast(executable)
        if fast is not None:
            return fast
    output = subprocess.run(["otool", "-l", str(executable)], check=True, capture_output=True, text=True).stdout
    found: list[str] = []
    in_build_version = False
    for line in output.splitlines():
        stripped = line.strip()
        if stripped.startswith("cmd "):
            in_build_version = stripped == "cmd LC_BUILD_VERSION"
        elif in_build_version and stripped.startswith("minos "):
            found.append(stripped.split()[1])
            in_build_version = False
    return found


def floor(app: Path, minos_reader=executable_minos) -> str:
    info_path = app / "Contents" / "Info.plist"
    with info_path.open("rb") as handle:
        info = plistlib.load(handle)
    declared = info.get("LSMinimumSystemVersion")
    if not isinstance(declared, str) or not declared.strip():
        raise FloorError(f"{info_path} has no LSMinimumSystemVersion; Sparkle would offer this build to every macOS")
    declared = declared.strip()
    images = []
    executable_name = info.get("CFBundleExecutable")
    if executable_name:
        images.append(("the executable's", app / "Contents" / "MacOS" / executable_name))
    images.append(("CmuxNextApp.framework's", app / APP_CODE_FRAMEWORK_BINARY))
    for what, image in images:
        if image.exists():
            for minos in minos_reader(image):
                if parse_version(declared) < parse_version(minos):
                    raise FloorError(
                        f"LSMinimumSystemVersion {declared} is below {what} deployment target {minos}; "
                        "older macOS would be offered a build that cannot launch"
                    )
    parse_version(declared)
    return declared


def items_for_archive(xml: str, archive: str) -> list[re.Match[str]]:
    names = {archive, urllib.parse.quote(archive)}
    matches = []
    for match in ITEM_RE.finditer(xml):
        # Only the full-archive enclosure counts; delta enclosures name other files.
        body = DELTAS_RE.sub("", match.group(0))
        if any(re.search(r'<enclosure[^>]*url="[^"]*/' + re.escape(name) + r'"', body) for name in names):
            matches.append(match)
    return matches


def enforce(xml: str, archive: str, minimum: str) -> str:
    want = parse_version(minimum)
    matches = items_for_archive(xml, archive)
    if not matches:
        raise FloorError(f"no appcast item has an enclosure for {archive}")
    for match in reversed(matches):
        item = match.group(0)
        found = MIN_RE.search(DELTAS_RE.sub("", item))
        if found:
            if parse_version(found.group(1)) != want:
                raise FloorError(
                    f"item for {archive} has sparkle:minimumSystemVersion {found.group(1)}, expected {minimum}"
                )
            continue
        anchor = re.search(r"\n(\s*)<enclosure", item)
        indent = anchor.group(1) if anchor else "            "
        insert_at = anchor.start() if anchor else item.index("<enclosure")
        element = f"\n{indent}<sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>"
        patched = item[:insert_at] + element + item[insert_at:]
        xml = xml[: match.start()] + patched + xml[match.end() :]
    return xml


def append_legacy(xml: str, item_xml: str, floor_version: str) -> str:
    item_match = ITEM_RE.search(item_xml)
    if not item_match:
        raise FloorError("legacy item file has no <item>")
    item = item_match.group(0)
    legacy_min = MIN_RE.search(item)
    if not legacy_min:
        raise FloorError("legacy item has no sparkle:minimumSystemVersion")
    if parse_version(legacy_min.group(1)) >= parse_version(floor_version):
        raise FloorError(f"legacy item requires macOS {legacy_min.group(1)}, not below the floor {floor_version}")
    version = VERSION_RE.search(item)
    if not version:
        raise FloorError("legacy item has no sparkle:version")
    existing = {m.group(1) for m in VERSION_RE.finditer(xml)}
    if version.group(1) in existing:
        return xml
    close = xml.rfind("</channel>")
    if close < 0:
        raise FloorError("appcast has no </channel>")
    item = DELTAS_RE.sub("", item)
    return xml[:close] + "    " + item.strip() + "\n    " + xml[close:]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p_floor = sub.add_parser("floor")
    p_floor.add_argument("app", type=Path)
    p_enforce = sub.add_parser("enforce")
    p_enforce.add_argument("appcast", type=Path)
    p_enforce.add_argument("--archive", required=True)
    p_enforce.add_argument("--minimum", required=True)
    p_legacy = sub.add_parser("append-legacy")
    p_legacy.add_argument("appcast", type=Path)
    p_legacy.add_argument("--item-file", required=True, type=Path)
    p_legacy.add_argument("--floor", required=True)
    args = parser.parse_args(argv)
    try:
        if args.command == "floor":
            print(floor(args.app))
        elif args.command == "enforce":
            args.appcast.write_text(enforce(args.appcast.read_text(encoding="utf-8"), args.archive, args.minimum), encoding="utf-8")
            print(f"appcast item for {args.archive} requires macOS {args.minimum}")
        else:
            xml = args.appcast.read_text(encoding="utf-8")
            patched = append_legacy(xml, args.item_file.read_text(encoding="utf-8"), args.floor)
            args.appcast.write_text(patched, encoding="utf-8")
            print("appended legacy item" if patched != xml else "legacy item already present")
    except FloorError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
