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

  macho_minos.py exports --out FILE [--libraries NAMES]
      Run ON a macOS of the floor's major version (a VM of that major): write
      the floor export list FILE from the live system libraries (dyld_info).
      NAMES (from `macho_minos.py libraries` on the build Mac) adds the newer
      SDK's Swift-exporting libraries to the ones the floor's own SDK names.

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
The list for the floor's major is used, else the oldest newer one.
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
from concurrent.futures import ThreadPoolExecutor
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
    if path is None:
        return None
    blob = path.read_bytes()
    if len(blob) % HASH_BYTES:
        raise MachOError(f"{path} is not a list of {HASH_BYTES}-byte hashes")
    return {blob[i : i + HASH_BYTES] for i in range(0, len(blob), HASH_BYTES)}


def too_new_imports(slice_info: dict, floor_exports: set[bytes]) -> list[tuple[str, str]]:
    """(symbol, library) of each strong Swift import from a system library that the floor does not export."""
    found = set()
    for symbol, lib, weak in slice_info.get("imports", []):
        if weak or not lib or not lib.startswith(SYSTEM_PREFIXES) or not symbol.startswith("_$s"):
            continue
        if NEWER_THAN_14.get(lib):  # the whole library is newer: the load check reports it
            continue
        if symbol_hash(symbol) not in floor_exports:
            found.add((symbol, lib))
    return sorted(found)


_MACHO_MAGIC_BYTES = frozenset((
    struct.pack(">I", FAT_MAGIC),
    struct.pack(">I", FAT_MAGIC_64),
    struct.pack("<I", MH_MAGIC_64),
    struct.pack("<I", MH_MAGIC),
))


def inspect(path: Path) -> list[dict] | None:
    """Parsed slices, or None when the file is not a Mach-O."""
    try:
        with path.open("rb") as handle:
            head = handle.read(8)
            if len(head) < 8 or head[:4] not in _MACHO_MAGIC_BYTES:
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


def scan(app: Path, floor: str, floor_exports: set[bytes] | None = None) -> dict:
    want = parse_version(floor)
    files, offenders = [], []
    declared = bundle_floor(app)
    if declared and parse_version(declared) > want:
        offenders.append({"file": "Contents/Info.plist", "problem": f"LSMinimumSystemVersion {declared} > {floor}"})
    # Preserve exact DFS ordering while inspecting candidate files concurrently.
    ordered_items: list[tuple[bool, str, Path]] = []
    inspect_paths: list[Path] = []
    stack = [(os.fspath(app), "")]
    while stack:
        cur_dir, rel_prefix = stack.pop()
        subdirs: list[tuple[str, str]] = []
        file_entries: list[tuple[str, str]] = []
        try:
            with os.scandir(cur_dir) as entries:
                for entry in entries:
                    if entry.is_symlink():
                        continue
                    if entry.is_dir(follow_symlinks=False):
                        subdirs.append((entry.path, f"{rel_prefix}{entry.name}/"))
                    else:
                        file_entries.append((entry.name, entry.path))
        except OSError:
            continue
        file_entries.sort(key=lambda item: item[0])
        for name, entry_path in file_entries:
            path = Path(entry_path)
            rel = f"{rel_prefix}{name}"
            is_nested_plist = (
                name == "Info.plist"
                and rel.endswith("Contents/Info.plist")
                and rel != "Contents/Info.plist"
            )
            ordered_items.append((is_nested_plist, rel, path))
            if not is_nested_plist:
                inspect_paths.append(path)
        subdirs.sort(key=lambda item: item[1], reverse=True)
        stack.extend(subdirs)

    if len(inspect_paths) > 1:
        workers = min(8, len(inspect_paths))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            inspected = list(pool.map(inspect, inspect_paths))
    else:
        inspected = [inspect(p) for p in inspect_paths]
    inspect_iter = iter(inspected)

    for is_nested_plist, rel, path in ordered_items:
        if is_nested_plist:
            nested = bundle_floor(path.parent.parent)
            if nested and parse_version(nested) > want:
                offenders.append({"file": rel, "problem": f"LSMinimumSystemVersion {nested} > {floor}"})
            continue
        slices = next(inspect_iter)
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
            if floor_exports is not None:
                for symbol, lib in too_new_imports(s, floor_exports):
                    offenders.append({"file": rel, "arch": s["arch"], "symbol": symbol, "library": lib,
                                      "problem": f"strong import of {symbol} from {lib}, which the floor's system "
                                                 "libraries do not export (dyld stops before main there): guard it "
                                                 "with if #available or use an older API"})
        for s in slices:
            s.pop("imports", None)
    return {"app": str(app), "floor": floor, "macho_count": len(files), "offenders": offenders, "files": files}


def _stub_install_name(stub: Path) -> str | None:
    text = stub.read_text(errors="replace")
    if "usr/lib/swift" not in str(stub) and "$s" not in text:
        return None
    for line in text.splitlines():
        if "install-name:" in line:
            return line.split("install-name:", 1)[1].strip().strip("'\"")
    return None


def swift_libraries(sdk: Path) -> list[str]:
    """Install names of the SDK's Swift libraries and of its frameworks whose stubs export Swift symbols."""
    stubs = sorted((sdk / "usr/lib/swift").glob("*.tbd")) + sorted((sdk / "System/Library/Frameworks").glob("*.framework/**/*.tbd"))
    if len(stubs) > 8:
        with ThreadPoolExecutor(max_workers=min(8, len(stubs))) as pool:
            found = pool.map(_stub_install_name, stubs)
            return sorted({name for name in found if name})
    return sorted({name for stub in stubs if (name := _stub_install_name(stub))})


def _dyld_exports_for(lib: str) -> tuple[bool, set[bytes]]:
    run = subprocess.run(["dyld_info", "-exports", lib], capture_output=True, text=True)
    if run.returncode != 0 or "-exports:" not in run.stdout:
        return False, set()
    return True, {
        symbol_hash(word)
        for line in run.stdout.splitlines()
        for word in line.split()
        if word.startswith("_$s")
    }


def write_floor_exports(out: Path, extra_libraries: list[str] | None = None) -> int:
    """Hash every Swift export of this OS's Swift libraries (dyld_info reads the shared cache) into OUT.

    The libraries are those the OS's own SDK names, plus extra_libraries: the install names of the SDK
    the app is built with (`libraries` on the build Mac), so a framework that only a newer SDK lists
    as exporting Swift is still read on the older OS (it exports nothing there, or less)."""
    sdk = Path(subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], check=True, capture_output=True, text=True).stdout.strip())
    libs = sorted(set(swift_libraries(sdk)) | set(extra_libraries or []))
    hashes, present = set(), 0
    if len(libs) > 1:
        workers = min(len(libs), max(4, os.cpu_count() or 4), 16)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            results = list(pool.map(_dyld_exports_for, libs))
    else:
        results = [_dyld_exports_for(lib) for lib in libs]
    for ok, lib_hashes in results:
        if ok:
            present += 1
            hashes.update(lib_hashes)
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
    p_exports.add_argument("--out", type=Path, required=True)
    p_exports.add_argument("--libraries", type=Path,
                           help="a file of extra install names, one a line (the output of `libraries` on the build Mac)")
    sub.add_parser("libraries", help="print the install names of this Mac's SDK Swift libraries (for exports --libraries)")
    args = parser.parse_args(argv)
    if args.command == "libraries":
        sdk = Path(subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"], check=True, capture_output=True, text=True).stdout.strip())
        print("\n".join(swift_libraries(sdk)))
        return 0
    if args.command == "exports":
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
        floor_exports = load_floor_exports(floor, args.exports_dir)
        if floor_exports is None:
            print(f"error: no Swift export list for macOS {floor} in {args.exports_dir} (make it with `exports` on that macOS)",
                  file=sys.stderr)
            return 2
        report = scan(args.app, floor, floor_exports)
        report["exports_list"] = floor_list(floor, args.exports_dir).name
    except MachOError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report, indent=1))
    else:
        print(f"{report['macho_count']} Mach-O files in {args.app.name}, floor macOS {floor}, Swift imports checked "
              f"against {report['exports_list']}")
        for item in report["offenders"]:
            print(f"OFFENDER {item['file']}{' [' + item['arch'] + ']' if item.get('arch') else ''}: {item['problem']}")
        if not report["offenders"]:
            print("every Mach-O loads on the floor")
    return 1 if report["offenders"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
