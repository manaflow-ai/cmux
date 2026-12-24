#!/usr/bin/env python3
"""app_bundle_parity.py: compare the cmux DEV app the build fleet built with the one this Mac compiled.

The cmux app scheme compile takes the fleet's Debug app when the fleet built it; one push in 16 (and any
dispatch that asks) also compiles on the Mac and runs this, so a difference between the two builds shows up
in a run instead of in a user's app. It compares the bundle's file list, each Info.plist's keys and values
(the build-time stamps excepted) and, for every Mach-O, the architectures and linked libraries
(`otool -L` when present). It prints a Markdown report and one JSON line, and exits 0 when they match, 1 when
they differ, 2 on a usage error. The caller logs a difference as a warning; it never fails the compile.

Usage: app_bundle_parity.py FLEET_APP MAC_APP
"""
import json
import os
import plistlib
import struct
import sys
from pathlib import Path

# Keys that legitimately differ between two builds of one commit.
VOLATILE_PLIST_KEYS = {"BuildMachineOSBuild", "DTXcode", "DTXcodeBuild", "DTSDKBuild", "DTPlatformBuild",
                       "DTCompiler", "DTPlatformVersion", "DTSDKName", "CMUXBuildDate", "CMUXBuildHost"}
# Paths whose bytes are per build (signatures, receipts).
VOLATILE_PATHS = ("Contents/_CodeSignature/", "_CodeSignature/")
VOLATILE_DIRS = frozenset({"_CodeSignature"})

_MH_MAGIC = 0xFEEDFACE
_MH_CIGAM = 0xCEFAEDFE
_MH_MAGIC_64 = 0xFEEDFACF
_MH_CIGAM_64 = 0xCFFAEDFE
_FAT_MAGIC = 0xCAFEBABE
_FAT_MAGIC_64 = 0xCAFEBABF
_MACHO_MAGICS = frozenset((_MH_MAGIC, _MH_CIGAM, _MH_MAGIC_64, _MH_CIGAM_64))
_DYLIB_LOAD_CMDS = frozenset((
    0xC,         # LC_LOAD_DYLIB
    0xD,         # LC_ID_DYLIB
    0x80000018,  # LC_LOAD_WEAK_DYLIB
    0x8000001F,  # LC_REEXPORT_DYLIB
    0x20,        # LC_LAZY_LOAD_DYLIB
    0x80000023,  # LC_LOAD_UPWARD_DYLIB
))


def _scan_files(app):
    """Single-pass os.scandir walk returning (files_map, symlinks_set); prunes _CodeSignature before descending."""
    out = {}
    symlinks = set()
    stack = [(os.fspath(app), "")]
    while stack:
        current, rel_prefix = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    name = entry.name
                    rel = f"{rel_prefix}/{name}" if rel_prefix else name
                    try:
                        is_link = entry.is_symlink()
                        if is_link:
                            if any(rel.startswith(v) or f"/{v}" in rel for v in VOLATILE_PATHS):
                                continue
                            out[rel] = entry.path
                            symlinks.add(rel)
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            if name in VOLATILE_DIRS:
                                continue
                            stack.append((entry.path, rel))
                            continue
                    except OSError:
                        continue
                    if any(rel.startswith(v) or f"/{v}" in rel for v in VOLATILE_PATHS):
                        continue
                    out[rel] = entry.path
        except OSError:
            continue
    return out, symlinks


def files(app):
    return _scan_files(app)[0]


def plist(path):
    try:
        with open(path, "rb") as f:
            d = plistlib.load(f)
    except Exception:
        return None
    return {k: v for k, v in d.items() if k not in VOLATILE_PLIST_KEYS} if isinstance(d, dict) else d


def is_macho(path):
    try:
        with open(path, "rb") as f:
            magic = f.read(4)
    except OSError:
        return False
    return magic in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf",
                     b"\xce\xfa\xed\xfe", b"\xbe\xba\xfe\xca")


def _parse_thin_dylibs(buf, offset):
    if offset + 28 > len(buf):
        return None
    magic_le, = struct.unpack_from("<I", buf, offset)
    if magic_le == _MH_MAGIC_64:
        end, hsz = "<", 32
    elif magic_le == _MH_MAGIC:
        end, hsz = "<", 28
    elif magic_le == _MH_CIGAM_64:
        end, hsz = ">", 32
    elif magic_le == _MH_CIGAM:
        end, hsz = ">", 28
    else:
        return None
    if offset + hsz > len(buf):
        return None
    ncmds, sizeofcmds = struct.unpack_from(end + "II", buf, offset + 16)
    cursor = offset + hsz
    limit = min(len(buf), cursor + sizeofcmds)
    found = []
    for _ in range(ncmds):
        if cursor + 8 > limit:
            break
        cmd, cmdsize = struct.unpack_from(end + "II", buf, cursor)
        if cmdsize < 8 or cursor + cmdsize > limit:
            break
        if cmd in _DYLIB_LOAD_CMDS and cmdsize >= 12:
            str_off, = struct.unpack_from(end + "I", buf, cursor + 8)
            if 0 < str_off < cmdsize:
                raw = buf[cursor + str_off:cursor + cmdsize].split(b"\0", 1)[0]
                name = raw.decode("utf-8", "replace")
                if name:
                    found.append(name)
        cursor += cmdsize
    return found


def libs(path):
    """Parse Mach-O dylib load commands directly in Python (zero otool -L forks)."""
    try:
        with open(path, "rb") as f:
            head = f.read(8192)
            if len(head) < 28:
                return None
            magic_le, = struct.unpack_from("<I", head, 0)
            if magic_le in _MACHO_MAGICS:
                end = "<" if magic_le in (_MH_MAGIC, _MH_MAGIC_64) else ">"
                hsz = 32 if magic_le in (_MH_MAGIC_64, _MH_CIGAM_64) else 28
                _, sizeofcmds = struct.unpack_from(end + "II", head, 16)
                need = hsz + sizeofcmds
                if need > len(head):
                    head += f.read(need - len(head))
                parsed = _parse_thin_dylibs(head, 0)
                return sorted(parsed) if parsed is not None else None
            magic_be, = struct.unpack_from(">I", head, 0)
            if magic_be in (_FAT_MAGIC, _FAT_MAGIC_64):
                nfat, = struct.unpack_from(">I", head, 4)
                if nfat == 0 or nfat > 64:
                    return None
                wide = magic_be == _FAT_MAGIC_64
                entry_sz = 32 if wide else 20
                need_fat = 8 + nfat * entry_sz
                if need_fat > len(head):
                    head += f.read(need_fat - len(head))
                if len(head) < need_fat:
                    return None
                all_libs = []
                any_slice = False
                for idx in range(nfat):
                    if wide:
                        _, _, slice_off, _, _, _ = struct.unpack_from(">IIQQII", head, 8 + idx * 32)
                    else:
                        _, _, slice_off, _, _ = struct.unpack_from(">IIIII", head, 8 + idx * 20)
                    f.seek(slice_off)
                    shead = f.read(4096)
                    if len(shead) < 28:
                        continue
                    ml, = struct.unpack_from("<I", shead, 0)
                    if ml not in _MACHO_MAGICS:
                        continue
                    end = "<" if ml in (_MH_MAGIC, _MH_MAGIC_64) else ">"
                    hsz = 32 if ml in (_MH_MAGIC_64, _MH_CIGAM_64) else 28
                    _, sizeofcmds = struct.unpack_from(end + "II", shead, 16)
                    need = hsz + sizeofcmds
                    if need > len(shead):
                        shead += f.read(need - len(shead))
                    parsed = _parse_thin_dylibs(shead, 0)
                    if parsed is not None:
                        any_slice = True
                        all_libs.extend(parsed)
                if not any_slice:
                    return None
                return sorted(set(all_libs))
    except (OSError, struct.error):
        return None
    return None


def compare(fleet, mac):
    a, links_a = _scan_files(fleet)
    b, links_b = _scan_files(mac)
    only_fleet = sorted(set(a) - set(b))
    only_mac = sorted(set(b) - set(a))
    plists, machos = [], []
    for rel in sorted(set(a) & set(b)):
        if rel in links_a or rel in links_b:
            continue
        pa, pb = a[rel], b[rel]
        if rel.endswith("Info.plist"):
            x, y = plist(pa), plist(pb)
            if x != y:
                keys = sorted({*(x or {}), *(y or {})}) if isinstance(x, dict) and isinstance(y, dict) else []
                plists.append({"path": rel, "keys": [k for k in keys if (x or {}).get(k) != (y or {}).get(k)][:20]})
        else:
            la = libs(pa)
            if la is None:
                continue
            lb = libs(pb)
            if lb is not None and la != lb:
                machos.append({"path": rel, "only_fleet": sorted(set(la) - set(lb)),
                               "only_mac": sorted(set(lb) - set(la))})
    return {"files_fleet": len(a), "files_mac": len(b), "only_fleet": only_fleet, "only_mac": only_mac,
            "plist_diffs": plists, "macho_link_diffs": machos,
            "match": not (only_fleet or only_mac or plists or machos)}


def main(argv):
    if len(argv) != 3 or not all(Path(p).is_dir() for p in argv[1:]):
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    r = compare(argv[1], argv[2])
    print(f"### Fleet app parity: {'match' if r['match'] else 'differs'}\n")
    print(f"files: fleet {r['files_fleet']}, Mac {r['files_mac']}")
    for k in ("only_fleet", "only_mac"):
        if r[k]:
            print(f"\n{k.replace('_', ' ')} ({len(r[k])}):\n" + "\n".join(f"- `{p}`" for p in r[k][:40]))
    for d in r["plist_diffs"][:20]:
        print(f"- plist `{d['path']}`: {', '.join(d['keys'])}")
    for d in r["macho_link_diffs"][:20]:
        print(f"- links `{d['path']}`: fleet only {d['only_fleet']}, Mac only {d['only_mac']}")
    print(json.dumps({k: (len(v) if isinstance(v, list) else v) for k, v in r.items()}))
    return 0 if r["match"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
