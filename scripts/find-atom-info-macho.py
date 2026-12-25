#!/usr/bin/env python3
"""Prints, NUL-separated, every Mach-O file under DIR that has LC_ATOM_INFO.

    scripts/find-atom-info-macho.py DIR

LC_ATOM_INFO is the link data of a mergeable library (ld -make_mergeable): a
static link into another image reads it, dyld never does. Prebuilt
frameworks such as Sentry.framework ship it. strip-release-bundle.sh removes
it with `strip -no_atom_info`. Thin and fat images are read; symlinks are
skipped, so a framework's top-level link is reported once, by its target.
"""

from __future__ import annotations

import os
import struct
import sys

LC_ATOM_INFO = 0x36
MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC, FAT_MAGIC_64 = 0xCAFEBABE, 0xCAFEBABF

# Extensions that can never be Mach-O images; skipping them avoids thousands of
# open/read/close syscalls when scanning Contents/Frameworks (CEF, Sparkle, etc.).
_NON_MACHO_EXTS = frozenset({
    ".abi.json", ".car", ".css", ".dat", ".gif", ".gz", ".h", ".hpp", ".html",
    ".icns", ".ico", ".jpeg", ".jpg", ".js", ".json", ".map", ".md", ".modulemap",
    ".nib", ".otf", ".pak", ".pdf", ".plist", ".png", ".storyboardc", ".strings",
    ".svg", ".swiftdoc", ".swiftinterface", ".swiftmodule", ".swiftsourceinfo",
    ".ttf", ".txt", ".woff", ".woff2", ".xcprivacy", ".xml",
})


def slice_offsets(f) -> list[int]:
    """File offsets of the 64-bit Mach-O images in f."""
    head = f.read(8)
    if len(head) < 8:
        return []
    if struct.unpack("<I", head[:4])[0] == MH_MAGIC_64:
        return [0]
    magic, count = struct.unpack(">II", head)
    if magic not in (FAT_MAGIC, FAT_MAGIC_64) or count > 32:
        return []
    size = 20 if magic == FAT_MAGIC else 32
    table = f.read(size * count)
    offsets = []
    for i in range(count):
        entry = table[i * size:(i + 1) * size]
        if magic == FAT_MAGIC:
            offsets.append(struct.unpack(">I", entry[8:12])[0])
        else:
            offsets.append(struct.unpack(">Q", entry[8:16])[0])
    return offsets


def has_atom_info(path: str) -> bool:
    with open(path, "rb") as f:
        for off in slice_offsets(f):
            f.seek(off)
            header = f.read(32)
            if len(header) < 32 or struct.unpack("<I", header[:4])[0] != MH_MAGIC_64:
                continue
            ncmds, sizeofcmds = struct.unpack("<II", header[16:24])
            cmds = f.read(sizeofcmds)
            p = 0
            for _ in range(ncmds):
                if p + 8 > len(cmds):
                    break
                cmd, cmdsize = struct.unpack("<II", cmds[p:p + 8])
                if cmd == LC_ATOM_INFO:
                    return True
                if cmdsize < 8:
                    break
                p += cmdsize
    return False


def _skip_non_macho_name(name: str) -> bool:
    dot = name.rfind(".")
    if dot <= 0:
        return False
    return name[dot:].lower() in _NON_MACHO_EXTS


def iter_atom_info_macho(root: str) -> list[str]:
    """Return sorted Mach-O paths under root containing LC_ATOM_INFO using os.scandir."""
    matches: list[str] = []
    stack = [root]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                entries = list(it)
        except OSError:
            continue
        subdirs: list[str] = []
        files: list[os.DirEntry[str]] = []
        for entry in entries:
            if entry.is_symlink():
                continue
            try:
                if entry.is_dir(follow_symlinks=False):
                    subdirs.append(entry.path)
                elif entry.is_file(follow_symlinks=False):
                    files.append(entry)
            except OSError:
                continue
        subdirs.sort(reverse=True)
        stack.extend(subdirs)
        files.sort(key=lambda e: e.name)
        for entry in files:
            if _skip_non_macho_name(entry.name):
                continue
            try:
                if has_atom_info(entry.path):
                    matches.append(entry.path)
            except (OSError, struct.error):
                continue
    return matches


def main(root: str) -> int:
    for path in iter_atom_info_macho(root):
        sys.stdout.write(path + "\0")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    sys.exit(main(sys.argv[1]))
