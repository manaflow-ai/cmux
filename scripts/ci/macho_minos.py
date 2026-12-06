#!/usr/bin/env python3
"""Find every Mach-O in an app bundle that cannot load on the bundle's macOS floor.

cmux-next declares LSMinimumSystemVersion 14.0. The bundle also carries Rust,
Zig, C++ and CEF binaries that are built outside Xcode, so the Xcode
deployment target alone does not prove they load on macOS 14. dyld refuses a
binary whose LC_BUILD_VERSION minos is newer than the running OS, and a strong
(non-weak) load of a system library that the OS does not have stops the
process before main.

  macho_minos.py scan APP [--floor 14.0] [--json]
      Walk APP, parse every Mach-O (thin or fat, every slice) with no external
      tool, and fail when:
        - a slice's minos (LC_BUILD_VERSION, or LC_VERSION_MIN_MACOSX) is newer
          than the floor, or a slice has no deployment target at all;
        - a slice strong-loads a system library in NEWER_THAN_14 (a library
          that macOS 14 does not ship; a weak load is fine);
        - the bundle's or a nested bundle's Info.plist LSMinimumSystemVersion
          is newer than the floor (LaunchServices refuses to start it);
        - a slice strong-imports a Swift symbol (`_$s...`) from a system library
          that the floor's system libraries do not export (FLOOR EXPORTS below).
      The floor defaults to the outer bundle's LSMinimumSystemVersion.
      exit 0 = every file loads on the floor, 1 = offenders, 2 = usage error.

  macho_minos.py linked APP
      Print the install name of every system library a Mach-O in APP loads,
      one a line: the --libraries input of vm.sh's exports suite.

  macho_minos.py exports --dump EXPORTS.txt.gz --out-dir DIR
      Make the full floor list DIR/exports-<version>.bin (+ .json) from the
      dump that scripts/fuzz/macos-matrix/vm.sh --suite exports took in a VM
      of that exact macOS release (dyld_info of each library the app links,
      re-exports followed): every exported symbol, C, Objective-C and Swift.

  macho_minos.py exports --out FILE [--libraries NAMES]
      (The older Swift-only list.) Run ON a macOS of the floor's major version
      with the Command Line Tools: write the Swift export list FILE from the
      live system libraries (dyld_info). NAMES (from `macho_minos.py libraries`
      on the build Mac) adds the newer SDK's Swift-exporting libraries.

FLOOR EXPORTS. The compiler weak-links (or refuses) an API newer than the
deployment target only when the SDK says so. The SDK's Swift interfaces do not
always say so: MacOSX27.sdk declares `os.Logger.isEnabled(type:)` with Logger's
macOS 11 availability, but libswiftos exports it only from macOS 26, so a NEXT
nightly that called it (898dc173, #66627) built clean and stopped in dyld before
main on macOS 15 ("Symbol not found: _$s2os6LoggerV9isEnabled..."). The symbol
check compares the binary's strong Swift imports from /usr/lib and /System with
what the floor really exports: macos-floor/swift-exports-<major>.bin beside this
script, the 40-bit BLAKE2b hashes of every Swift symbol exported by that macOS's
Swift libraries and Swift-exporting frameworks (made by `exports` on that OS).
FULL FLOOR LISTS (exports-<version>.bin, 2026-12-04). A Swift-only list of a major's
newest release misses two kinds of dyld stop before main on the floor itself: a
symbol a later release of the same major added (a list made on 14.8.7 has every
14.x addition, so 14.0 is not checked at all), and a C function or an
Objective-C class (`_OBJC_CLASS_$_...`) the SDK declares with no availability.
A full list is made in a VM of the exact floor release (vm.sh --suite exports,
then `exports --dump`) and holds every symbol those libraries export, and its
.json names the libraries the floor has. With one, scan checks every strong
import from a system library and every strong load of a library the floor
lacks. The full list used is the newest one whose version is not above the
floor (exports-14.0.bin for 14.0); without one, the Swift-only list below.
The Swift-only list for the floor's major is used, else the oldest newer one.
swift-exports-14.bin was made on macOS 14.8.7 in a Tart VM (CI has no macOS 14
runner), with the macOS 27 SDK's library names (`exports --libraries`): it is the
14.0 floor's list. swift-exports-15.bin (macOS 15.7.4) stood in for it before
2026-12-02 and caught only symbols newer than macOS 15, not one new in 15 itself
(RangeSet's moveSubranges, for one).
Membership is checked against the union of all libraries (a symbol that moved
to a re-exported library still counts). A weak import is fine: it is what
`if #available` produces.

Pure Python (stdlib only): it runs on a Linux build host as well as on a Mac.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import struct
import subprocess
import sys
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
MH_MAGIC = 0xFEEDFACE
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
LC_REQ_DYLD = 0x80000000
LC_LOAD_DYLIB = 0x0C
LC_LOAD_WEAK_DYLIB = 0x18 | LC_REQ_DYLD
LC_REEXPORT_DYLIB = 0x1F | LC_REQ_DYLD
LC_LAZY_LOAD_DYLIB = 0x20
LC_LOAD_UPWARD_DYLIB = 0x23 | LC_REQ_DYLD
LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x22 | LC_REQ_DYLD
LC_DYLD_CHAINED_FIXUPS = 0x34 | LC_REQ_DYLD
DYLIB_COMMANDS = (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB)
SYSTEM_PREFIXES = ("/usr/lib/", "/System/Library/")
HASH_BYTES = 5
FLOOR_DIR = Path(__file__).resolve().parent / "macos-floor"

# Every checked-in floor list, by path from this script's folder. scan finds them by glob; this names them so the
# app build's input scan (tests/test_cmux_next_route.py native_script_reads) sees each one as read by this script
# and a change to a list runs the app compiles and their floor check. tests/test_ci_macho_minos_floor_symbols.py
# fails when a list in macos-floor/ is missing here.
FLOOR_LISTS = (
    "macos-floor/exports-14.0.bin",
    "macos-floor/exports-14.0.json",
    "macos-floor/swift-exports-14.bin",
    "macos-floor/swift-exports-15.bin",
)

PLATFORM_MACOS = 1
PLATFORM_MACCATALYST = 6
FILE_TYPES = {1: "object", 2: "execute", 6: "dylib", 8: "bundle", 9: "dylib_stub", 10: "dsym", 11: "kext_bundle"}
CPU_TYPES = {0x01000007: "x86_64", 0x0100000C: "arm64", 7: "i386", 12: "arm"}

# System libraries that macOS 14 does not have. A strong load of any of them
# stops the process on macOS 14 before main ("Library not loaded"). Add a
# library here when the SDK gains one that cmux links; weak-link it (Swift:
# `-weak_framework`, or let the compiler weak-link under `#available`).
# /usr/lib/swift sources (MacOSX27.sdk usr/lib/swift, checked 2026-10-18): a
# library whose .tbd sends older targets to another install name with
# `$ld$previous$<old>$$1$<from>$<to>$` first exists at <to> (the Darwin split:
# libswift_errno ... libswiftunistd at 15.0, libswift_DarwinFoundation1-3 at
# 26.0, libswiftCompatibilitySpan in /usr/lib/swift at 26.0); a library with no
# redirect takes its module's availability (Synchronization 15.0, Runtime 26.0)
# or its Swift release (_Volatile and System_Foundation are Swift 6.2, macOS 26).
# A binary built with minos 14 links the old names; a minos 15+ binary (the
# cx-sisy8 dev helper) links the new ones, so the minos check fires as well.
NEWER_THAN_14 = {
    # macOS 15
    "/System/Library/Frameworks/SwiftUICore.framework/Versions/A/SwiftUICore": "15.0",
    "/System/Library/Frameworks/CoreHID.framework/Versions/A/CoreHID": "15.0",
    "/System/Library/Frameworks/MediaExtension.framework/Versions/A/MediaExtension": "15.0",
    "/System/Library/Frameworks/TranslationUIProvider.framework/Versions/A/TranslationUIProvider": "15.0",
    "/System/Library/Frameworks/DeviceDiscoveryUI.framework/Versions/A/DeviceDiscoveryUI": "15.0",
    "/System/Library/Frameworks/ExtensionFoundation.framework/Versions/A/ExtensionFoundation": "15.0",
    "/System/Library/Frameworks/ExtensionKit.framework/Versions/A/ExtensionKit": "13.0",
    "/usr/lib/swift/libswiftSynchronization.dylib": "15.0",
    "/usr/lib/swift/libswift_Builtin_float.dylib": "15.0",
    "/usr/lib/swift/libswift_errno.dylib": "15.0",
    "/usr/lib/swift/libswift_math.dylib": "15.0",
    "/usr/lib/swift/libswift_signal.dylib": "15.0",
    "/usr/lib/swift/libswift_stdio.dylib": "15.0",
    "/usr/lib/swift/libswift_time.dylib": "15.0",
    "/usr/lib/swift/libswiftsys_time.dylib": "15.0",
    "/usr/lib/swift/libswiftunistd.dylib": "15.0",
    # macOS 26
    "/usr/lib/swift/libswift_DarwinFoundation1.dylib": "26.0",
    "/usr/lib/swift/libswift_DarwinFoundation2.dylib": "26.0",
    "/usr/lib/swift/libswift_DarwinFoundation3.dylib": "26.0",
    "/usr/lib/swift/libswiftCompatibilitySpan.dylib": "26.0",
    "/usr/lib/swift/libswiftRuntime.dylib": "26.0",
    "/usr/lib/swift/libswift_Volatile.dylib": "26.0",
    "/usr/lib/swift/libswiftSystem_Foundation.dylib": "26.0",
    "/System/Library/Frameworks/FoundationModels.framework/Versions/A/FoundationModels": "26.0",
    "/System/Library/Frameworks/AlarmKit.framework/Versions/A/AlarmKit": "26.0",
    "/System/Library/Frameworks/SpeechAnalyzer.framework/Versions/A/SpeechAnalyzer": "26.0",
}


class MachOError(Exception):
    pass


def parse_version(text: str) -> tuple[int, int, int]:
    parts = text.strip().split(".")
    if not 1 <= len(parts) <= 3 or not all(p.isdigit() for p in parts):
        raise MachOError(f"not a macOS version: {text!r}")
    numbers = [int(p) for p in parts] + [0] * (3 - len(parts))
    return numbers[0], numbers[1], numbers[2]


def decode_version(value: int) -> str:
    major, minor, patch = value >> 16, (value >> 8) & 0xFF, value & 0xFF
    return f"{major}.{minor}" + (f".{patch}" if patch else "")


def _slices(data: bytes) -> list[tuple[int, int]]:
    """(offset, size) of every thin slice; empty when not a Mach-O."""
    if len(data) < 8:
        return []
    magic_be = struct.unpack(">I", data[:4])[0]
    if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
        count = struct.unpack(">I", data[4:8])[0]
        if count == 0 or count > 32:  # Java class files share 0xCAFEBABE
            return []
        out = []
        for i in range(count):
            if magic_be == FAT_MAGIC:
                _, _, offset, size, _ = struct.unpack(">iiIII", data[8 + i * 20 : 28 + i * 20])
            else:
                _, _, offset, size, _, _ = struct.unpack(">iiQQII", data[8 + i * 32 : 40 + i * 32])
            out.append((offset, size))
        return out
    magic_le = struct.unpack("<I", data[:4])[0]
    if magic_le in (MH_MAGIC_64, MH_MAGIC):
        return [(0, len(data))]
    return []


def parse_slice(data: bytes, offset: int) -> dict:
    magic = struct.unpack("<I", data[offset : offset + 4])[0]
    if magic not in (MH_MAGIC_64, MH_MAGIC):
        raise MachOError(f"bad slice magic {magic:#x} at {offset}")
    is64 = magic == MH_MAGIC_64
    cputype, _, filetype, ncmds, _sizeofcmds, _flags = struct.unpack("<iiIIII", data[offset + 4 : offset + 28])
    cursor = offset + (32 if is64 else 28)
    info = {"arch": CPU_TYPES.get(cputype, hex(cputype)), "filetype": FILE_TYPES.get(filetype, str(filetype)),
            "minos": None, "sdk": None, "platform": None, "strong": [], "weak": []}
    dylibs: list[str] = []  # in load order: a bind's library ordinal is its index + 1
    chained = dyld_info = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", data[cursor : cursor + 8])
        if cmdsize < 8:
            raise MachOError("load command size < 8")
        if cmd == LC_BUILD_VERSION:
            platform, minos, sdk = struct.unpack("<III", data[cursor + 8 : cursor + 20])
            # A zippered binary has a macOS and a Mac Catalyst entry: the macOS one counts.
            if info["platform"] is None or platform == PLATFORM_MACOS:
                info.update(platform=platform, minos=decode_version(minos), sdk=decode_version(sdk))
        elif cmd == LC_VERSION_MIN_MACOSX:
            version, sdk = struct.unpack("<II", data[cursor + 8 : cursor + 16])
            info.update(platform=PLATFORM_MACOS, minos=decode_version(version), sdk=decode_version(sdk))
        elif cmd in DYLIB_COMMANDS:
            name_offset = struct.unpack("<I", data[cursor + 8 : cursor + 12])[0]
            raw = data[cursor + name_offset : cursor + cmdsize]
            name = raw.split(b"\0", 1)[0].decode("utf-8", "replace")
            info["weak" if cmd == LC_LOAD_WEAK_DYLIB else "strong"].append(name)
            dylibs.append(name)
        elif cmd == LC_DYLD_CHAINED_FIXUPS:
            chained = struct.unpack("<II", data[cursor + 8 : cursor + 16])
        elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY):
            dyld_info = struct.unpack("<10I", data[cursor + 8 : cursor + 48])
        cursor += cmdsize
    weak_libs = set(info["weak"])
    imports = []
    if chained:
        raw_imports = _chained_imports(data, offset + chained[0], chained[1])
    elif dyld_info:
        raw_imports = []
        for off, size in ((dyld_info[2], dyld_info[3]), (dyld_info[6], dyld_info[7])):  # bind, lazy bind
            if size:
                raw_imports += _bind_imports(data[offset + off : offset + off + size], is64)
    else:
        raw_imports = []
    for symbol, ordinal, weak in raw_imports:
        lib = dylibs[ordinal - 1] if 1 <= ordinal <= len(dylibs) else None
        imports.append((symbol, lib, weak or lib in weak_libs))
    info["imports"] = imports
    return info


def _chained_imports(data: bytes, start: int, size: int) -> list[tuple[str, int, bool]]:
    """(symbol, library ordinal, weak) of every import in an LC_DYLD_CHAINED_FIXUPS payload."""
    if size < 28:
        return []
    _version, _starts, imports_off, symbols_off, count, fmt, symbols_fmt = struct.unpack("<7I", data[start : start + 28])
    if symbols_fmt != 0:
        raise MachOError(f"compressed chained-fixup symbols (format {symbols_fmt}) are not supported")
    table, names = start + imports_off, start + symbols_off
    out = []
    for i in range(count):
        if fmt in (1, 2):  # DYLD_CHAINED_IMPORT, DYLD_CHAINED_IMPORT_ADDEND
            raw = struct.unpack("<I", data[table + i * 4 * fmt : table + i * 4 * fmt + 4])[0]
            ordinal, weak, name_off = raw & 0xFF, bool(raw >> 8 & 1), raw >> 9
            ordinal = ordinal - 0x100 if ordinal >= 0xF0 else ordinal  # BIND_SPECIAL_DYLIB_* (self, main, flat, weak)
        elif fmt == 3:  # DYLD_CHAINED_IMPORT_ADDEND64
            raw = struct.unpack("<Q", data[table + i * 16 : table + i * 16 + 8])[0]
            ordinal, weak, name_off = raw & 0xFFFF, bool(raw >> 16 & 1), raw >> 32
            ordinal = ordinal - 0x10000 if ordinal >= 0xFFF0 else ordinal
        else:
            raise MachOError(f"unknown chained-fixup import format {fmt}")
        end = data.index(b"\0", names + name_off)
        out.append((data[names + name_off : end].decode("utf-8", "replace"), ordinal, weak))
    return out


def _uleb(buf: bytes, i: int) -> tuple[int, int]:
    value = shift = 0
    while True:
        byte = buf[i]
        i += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return value, i


def _bind_imports(buf: bytes, is64: bool) -> list[tuple[str, int, bool]]:
    """(symbol, library ordinal, weak) of every bind in an LC_DYLD_INFO bind or lazy-bind opcode stream."""
    out, i, ordinal, symbol, weak = [], 0, 0, None, False
    while i < len(buf):
        byte = buf[i]
        i += 1
        op, imm = byte & 0xF0, byte & 0x0F
        if op == 0x10:  # SET_DYLIB_ORDINAL_IMM
            ordinal = imm
        elif op == 0x20:  # SET_DYLIB_ORDINAL_ULEB
            ordinal, i = _uleb(buf, i)
        elif op == 0x30:  # SET_DYLIB_SPECIAL_IMM
            ordinal = (imm | 0xF0) - 0x100 if imm else 0
        elif op == 0x40:  # SET_SYMBOL_TRAILING_FLAGS_IMM
            end = buf.index(b"\0", i)
            symbol, weak, i = buf[i:end].decode("utf-8", "replace"), bool(imm & 1), end + 1
        elif op in (0x60, 0x70, 0x80, 0xA0):  # SET_ADDEND_SLEB, SET_SEGMENT_AND_OFFSET_ULEB, ADD_ADDR_ULEB, DO_BIND_ADD_ADDR_ULEB
            _, i = _uleb(buf, i)
            if op == 0xA0 and symbol:
                out.append((symbol, ordinal, weak))
        elif op in (0x90, 0xB0):  # DO_BIND, DO_BIND_ADD_ADDR_IMM_SCALED
            if symbol:
                out.append((symbol, ordinal, weak))
        elif op == 0xC0:  # DO_BIND_ULEB_TIMES_SKIPPING_ULEB
            _, i = _uleb(buf, i)
            _, i = _uleb(buf, i)
            if symbol:
                out.append((symbol, ordinal, weak))
        elif op == 0xD0:  # THREADED: SET_BIND_ORDINAL_TABLE_SIZE_ULEB takes a ULEB, APPLY none
            if imm == 0:
                _, i = _uleb(buf, i)
        # 0x00 DONE (lazy streams continue past it) and 0x50 SET_TYPE_IMM carry no operand.
    return out


def symbol_hash(symbol: str) -> bytes:
    return hashlib.blake2b(symbol.encode(), digest_size=HASH_BYTES).digest()


def full_floor_list(floor: str, directory: Path = FLOOR_DIR) -> Path | None:
    """The full list (exports-<version>.bin) of the newest release of the floor's major not above the floor, else
    None. A list of a release above the floor would pass a symbol that release added, and a list of an older major
    would fail every symbol the floor's major added, so neither stands in for the floor."""
    want = parse_version(floor)
    lists = []
    for path in directory.glob("exports-*.bin"):
        try:
            lists.append((parse_version(path.stem.split("-", 1)[1]), path))
        except MachOError:
            continue
    usable = sorted((v, p) for v, p in lists if v <= want and v[0] == want[0])
    return usable[-1][1] if usable else None


def load_hashes(path: Path) -> set[bytes]:
    blob = path.read_bytes()
    if len(blob) % HASH_BYTES:
        raise MachOError(f"{path} is not a list of {HASH_BYTES}-byte hashes")
    return {blob[i : i + HASH_BYTES] for i in range(0, len(blob), HASH_BYTES)}


def load_full_floor(floor: str, directory: Path = FLOOR_DIR) -> tuple[set[bytes], dict[str, bool], Path] | None:
    """(export hashes, {library: the floor has it} for every library the list examined, list path) of
    full_floor_list(), or None."""
    path = full_floor_list(floor, directory)
    if path is None:
        return None
    try:
        meta = json.loads(path.with_suffix(".json").read_text())
        libraries = {lib: True for lib in meta["libraries_present"]}
        libraries.update({lib: False for lib in meta["libraries_absent"]})
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise MachOError(f"{path.with_suffix('.json')} is missing or not a full floor list's record: {error}") from error
    return load_hashes(path), libraries, path


def floor_list(floor: str, directory: Path = FLOOR_DIR) -> Path | None:
    """The export list for the floor's major, else the oldest list of a newer major (a symbol that macOS adds in
    between is then not caught for the floor itself), else None."""
    want = parse_version(floor)[0]
    lists = sorted((int(p.stem.rsplit("-", 1)[1]), p) for p in directory.glob("swift-exports-*.bin")
                   if p.stem.rsplit("-", 1)[1].isdigit())
    newer = [p for major, p in lists if major >= want]
    return newer[0] if newer else None


def load_floor_exports(floor: str, directory: Path = FLOOR_DIR) -> set[bytes] | None:
    """The Swift export hashes of floor_list(), or None when there is none."""
    path = floor_list(floor, directory)
    return None if path is None else load_hashes(path)


def too_new_imports(slice_info: dict, floor_exports: set[bytes], examined: dict[str, bool] | None = None) -> list[tuple[str, str]]:
    """(symbol, library) of each strong import from a system library that the floor does not export: Swift
    symbols only, or with examined (a full list's libraries) every symbol, C and Objective-C included, from
    each library the list examined and the floor has."""
    found = set()
    for symbol, lib, weak in slice_info.get("imports", []):
        if weak or not lib or not lib.startswith(SYSTEM_PREFIXES) or not (examined is not None or symbol.startswith("_$s")):
            continue
        if NEWER_THAN_14.get(lib):  # the whole library is newer: the load check reports it
            continue
        if examined is not None and not examined.get(lib, False):  # absent (the load check) or not examined
            continue
        if symbol_hash(symbol) not in floor_exports:
            found.add((symbol, lib))
    return sorted(found)


def inspect(path: Path) -> list[dict] | None:
    """Parsed slices, or None when the file is not a Mach-O."""
    try:
        with path.open("rb") as handle:
            head = handle.read(8)
            magics = (FAT_MAGIC, FAT_MAGIC_64, MH_MAGIC_64, MH_MAGIC)
            if len(head) < 8 or (struct.unpack(">I", head[:4])[0] not in magics[:2]
                                 and struct.unpack("<I", head[:4])[0] not in magics[2:]):
                return None
            handle.seek(0)
            data = handle.read()
    except OSError:
        return None
    slices = _slices(data)
    if not slices:
        return None
    return [parse_slice(data, offset) for offset, _ in slices]


def bundle_floor(app: Path) -> str | None:
    info_path = app / "Contents" / "Info.plist"
    if not info_path.exists():
        return None
    with info_path.open("rb") as handle:
        value = plistlib.load(handle).get("LSMinimumSystemVersion")
    return value.strip() if isinstance(value, str) and value.strip() else None


def scan(app: Path, floor: str, floor_exports: set[bytes] | None = None, floor_libraries: dict[str, bool] | None = None) -> dict:
    """With floor_libraries (a full list: {library: the floor has it}), floor_exports holds every symbol and a strong
    load of a library the floor lacks is an offender too. A system library the list never examined (one the app
    newly links, or a private one) fails as a strong load and is named in `unexamined`: add it to the list
    (vm.sh --suite exports) to cover it. A weak load of one passes (dyld skips a missing weak library)."""
    unexamined: set[str] = set()
    want = parse_version(floor)
    files, offenders = [], []
    declared = bundle_floor(app)
    if declared and parse_version(declared) > want:
        offenders.append({"file": "Contents/Info.plist", "problem": f"LSMinimumSystemVersion {declared} > {floor}"})
    for root, dirs, names in os.walk(app):
        dirs.sort()
        for name in sorted(names):
            path = Path(root) / name
            if path.is_symlink():
                continue
            rel = str(path.relative_to(app))
            if name == "Info.plist" and rel.endswith("Contents/Info.plist") and rel != "Contents/Info.plist":
                nested = bundle_floor(path.parent.parent)
                if nested and parse_version(nested) > want:
                    offenders.append({"file": rel, "problem": f"LSMinimumSystemVersion {nested} > {floor}"})
                continue
            slices = inspect(path)
            if slices is None:
                continue
            files.append({"file": rel, "slices": slices})
            for s in slices:
                if s["filetype"] in ("object", "dsym"):
                    continue
                if s["minos"] is None:
                    offenders.append({"file": rel, "arch": s["arch"], "problem": "no deployment target (LC_BUILD_VERSION)"})
                elif s["platform"] not in (PLATFORM_MACOS, PLATFORM_MACCATALYST):
                    offenders.append({"file": rel, "arch": s["arch"], "problem": f"platform {s['platform']} is not macOS"})
                elif parse_version(s["minos"]) > want:
                    offenders.append({"file": rel, "arch": s["arch"], "problem": f"minos {s['minos']} > {floor}", "sdk": s["sdk"]})
                for lib in s["strong"]:
                    since = NEWER_THAN_14.get(lib)
                    if since and parse_version(since) > want:
                        offenders.append({"file": rel, "arch": s["arch"], "problem": f"strong load of {lib} (macOS {since}+)"})
                    elif floor_libraries is not None and floor_libraries.get(lib) is False:
                        offenders.append({"file": rel, "arch": s["arch"], "library": lib,
                                          "problem": f"strong load of {lib}, which macOS {floor} does not have"})
                if floor_libraries is not None:
                    for lib in s["strong"]:
                        if lib.startswith(SYSTEM_PREFIXES) and lib not in floor_libraries:
                            unexamined.add(lib)
                            offenders.append({"file": rel, "arch": s["arch"], "library": lib,
                                              "problem": f"strong load of {lib}, which the floor list never examined: "
                                                         "nothing proves macOS {floor} has it or its symbols (add it to "
                                                         "the list: scripts/fuzz/macos-matrix/vm.sh --suite exports)".replace("{floor}", floor)})
                if floor_exports is not None:
                    for symbol, lib in too_new_imports(s, floor_exports, floor_libraries):
                        offenders.append({"file": rel, "arch": s["arch"], "symbol": symbol, "library": lib,
                                          "problem": f"strong import of {symbol} from {lib}, which the floor's system "
                                                     "libraries do not export (dyld stops the process there: before main "
                                                     "for a chained-fixup bind, at the first call for a lazy bind): guard "
                                                     "it with if #available, look it up with dlsym, or use an older API"})
            for s in slices:
                s.pop("imports", None)
    return {"app": str(app), "floor": floor, "macho_count": len(files), "offenders": offenders, "files": files,
            "unexamined": sorted(unexamined)}


def linked_libraries(app: Path) -> list[str]:
    """Install names of the system libraries any Mach-O in app loads (strong or weak)."""
    names = set()
    for root, _dirs, files in os.walk(app):
        for name in files:
            path = Path(root) / name
            if path.is_symlink():
                continue
            for s in inspect(path) or []:
                names.update(lib for lib in s["strong"] + s["weak"] if lib.startswith(SYSTEM_PREFIXES))
    return sorted(names)


def parse_dump(text: str) -> tuple[dict, dict[str, list[str]], set[str]]:
    """(sw_vers fields, library -> exported symbols, libraries dyld_info opened) of a vm.sh exports dump. A
    library dyld_info could not open is not on that macOS."""
    sw, libs, current, opened = {}, {}, None, set()
    section = ""
    for line in text.splitlines():
        if line.startswith("### "):
            current, section = line[4:].strip(), "exports"
            if current != "sw_vers":
                libs.setdefault(current, [])
            continue
        if line.startswith("#### "):  # the library's dependents (re-exports), after its exports
            section = line[5:].strip()
            continue
        if current == "sw_vers":
            if ":" in line:
                key, value = line.split(":", 1)
                sw[key.strip()] = value.strip()
            continue
        if current is None or section != "exports":
            continue
        words = line.split()
        if words == ["-exports:"]:
            opened.add(current)  # dyld_info read the library: it is on this macOS (an umbrella exports nothing itself)
        elif len(words) >= 2 and words[0] == "[re-export]":
            libs[current].append(words[1])
        elif len(words) >= 2 and words[0].startswith("0x"):
            # "0x… _name", "0x… _name [resolver=0x…]", "[weak-def]"…; most names start with _, a few do not
            # (dyld_stub_binder).
            libs[current].append(words[1])
    return sw, {lib: symbols for lib, symbols in libs.items()}, opened


def write_full_floor(dump: Path, out_dir: Path) -> int:
    import gzip
    text = (gzip.open(dump, "rt", errors="replace") if dump.suffix == ".gz" else dump.open(errors="replace")).read()
    sw, libs, opened = parse_dump(text)
    version = sw.get("ProductVersion", "")
    try:
        parse_version(version)
    except MachOError:
        print(f"error: {dump} has no sw_vers ProductVersion", file=sys.stderr)
        return 2
    present = sorted(lib for lib in libs if lib in opened)
    hashes = {symbol_hash(s) for symbols in libs.values() for s in symbols}
    if not hashes:
        print("error: the dump has no exports", file=sys.stderr)
        return 2
    out_dir.mkdir(parents=True, exist_ok=True)
    out = out_dir / f"exports-{version}.bin"
    out.write_bytes(b"".join(sorted(hashes)))
    meta = {"product_version": version, "build_version": sw.get("BuildVersion"), "symbols": len(hashes),
            "libraries_present": present, "libraries_absent": sorted(lib for lib in libs if lib not in opened),
            "made_by": "scripts/fuzz/macos-matrix/vm.sh --suite exports, then scripts/ci/macho_minos.py exports --dump"}
    out.with_suffix(".json").write_text(json.dumps(meta, indent=1) + "\n")
    print(f"{out}: {len(hashes)} exports of {len(present)} libraries on macOS {version} ({sw.get('BuildVersion')}); "
          f"{len(meta['libraries_absent'])} named libraries absent")
    return 0


def swift_libraries(sdk: Path) -> list[str]:
    """Install names of the SDK's Swift libraries and of its frameworks whose stubs export Swift symbols."""
    names = set()
    stubs = sorted((sdk / "usr/lib/swift").glob("*.tbd")) + sorted((sdk / "System/Library/Frameworks").glob("*.framework/**/*.tbd"))
    for stub in stubs:
        text = stub.read_text(errors="replace")
        if "usr/lib/swift" not in str(stub) and "$s" not in text:
            continue
        for line in text.splitlines():
            if "install-name:" in line:
                names.add(line.split("install-name:", 1)[1].strip().strip("'\""))
                break
    return sorted(names)


def write_floor_exports(out: Path, extra_libraries: list[str] | None = None) -> int:
    """Hash every Swift export of this OS's Swift libraries (dyld_info reads the shared cache) into OUT.

    The libraries are those the OS's own SDK names, plus extra_libraries: the install names of the SDK
    the app is built with (`libraries` on the build Mac), so a framework that only a newer SDK lists
    as exporting Swift is still read on the older OS (it exports nothing there, or less)."""
    sdk = Path(subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], check=True, capture_output=True, text=True).stdout.strip())
    libs = sorted(set(swift_libraries(sdk)) | set(extra_libraries or []))
    hashes, present = set(), 0
    for lib in libs:
        run = subprocess.run(["dyld_info", "-exports", lib], capture_output=True, text=True)
        if run.returncode != 0 or "-exports:" not in run.stdout:
            continue
        present += 1
        hashes.update(symbol_hash(word) for line in run.stdout.splitlines() for word in line.split() if word.startswith("_$s"))
    if not hashes:
        print("error: dyld_info found no Swift exports", file=sys.stderr)
        return 2
    out.write_bytes(b"".join(sorted(hashes)))
    os_version = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    print(f"{out}: {len(hashes)} Swift exports of {present}/{len(libs)} libraries on macOS {os_version} (SDK {sdk.name})")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p_scan = sub.add_parser("scan")
    p_scan.add_argument("app", type=Path)
    p_scan.add_argument("--floor")
    p_scan.add_argument("--json", action="store_true", help="print the full per-file report")
    p_scan.add_argument("--exports-dir", type=Path, default=FLOOR_DIR, help="where swift-exports-<major>.bin lives")
    p_exports = sub.add_parser("exports")
    p_exports.add_argument("--out", type=Path)
    p_exports.add_argument("--dump", type=Path, help="a vm.sh --suite exports dump (exports.txt.gz): make the full list")
    p_exports.add_argument("--out-dir", type=Path, default=FLOOR_DIR, help="with --dump: where exports-<version>.bin goes")
    p_linked = sub.add_parser("linked", help="print the system libraries the Mach-Os in APP load")
    p_linked.add_argument("app", type=Path)
    p_exports.add_argument("--libraries", type=Path,
                           help="a file of extra install names, one a line (the output of `libraries` on the build Mac)")
    sub.add_parser("libraries", help="print the install names of this Mac's SDK Swift libraries (for exports --libraries)")
    args = parser.parse_args(argv)
    if args.command == "libraries":
        sdk = Path(subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], check=True, capture_output=True, text=True).stdout.strip())
        print("\n".join(swift_libraries(sdk)))
        return 0
    if args.command == "linked":
        print("\n".join(linked_libraries(args.app)))
        return 0
    if args.command == "exports" and args.dump:
        return write_full_floor(args.dump, args.out_dir)
    if args.command == "exports":
        if not args.out:
            parser.error("exports needs --dump or --out")
        extra = [l.strip() for l in args.libraries.read_text().splitlines() if l.strip()] if args.libraries else []
        return write_floor_exports(args.out, extra)
    if not args.app.is_dir():
        print(f"error: {args.app} is not a bundle directory", file=sys.stderr)
        return 2
    floor = args.floor or bundle_floor(args.app)
    if not floor:
        print(f"error: {args.app} has no LSMinimumSystemVersion and no --floor was given", file=sys.stderr)
        return 2
    try:
        full = load_full_floor(floor, args.exports_dir)
        if full is not None:
            report = scan(args.app, floor, full[0], full[1])
            report["exports_list"] = full[2].name
            floor_exports = full[0]
        else:
            floor_exports = load_floor_exports(floor, args.exports_dir)
        if floor_exports is None:
            print(f"error: no Swift export list for macOS {floor} in {args.exports_dir} (make it with `exports` on that macOS)",
                  file=sys.stderr)
            return 2
        if full is None:
            report = scan(args.app, floor, floor_exports)
            report["exports_list"] = floor_list(floor, args.exports_dir).name
    except MachOError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report, indent=1))
    else:
        print(f"{report['macho_count']} Mach-O files in {args.app.name}, floor macOS {floor}, "
              f"{'every' if full is not None else 'Swift'} system import checked "
              f"against {report['exports_list']}")
        for item in report["offenders"]:
            print(f"OFFENDER {item['file']}{' [' + item['arch'] + ']' if item.get('arch') else ''}: {item['problem']}")
        if not report["offenders"]:
            print("every Mach-O loads on the floor")
    return 1 if report["offenders"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
