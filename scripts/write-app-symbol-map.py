#!/usr/bin/env python3
"""Writes the app symbol map of a Mach-O image before the release strip.

    scripts/write-app-symbol-map.py [--reader BINARY] [--names-from DWARF] IMAGE OUT
    scripts/write-app-symbol-map.py --thin IMAGE OUT

--thin keeps only the record matching the thinned image's UUID. Copy it
verbatim: the image has already been stripped and cannot recreate the names.

--reader names the binary that reads OUT; OUT takes the first format unless it
holds the CMXSYM2 magic (a client built before CMXSYM2 reads only CMXSYM1).

--names-from names the image's dSYM binary (CmuxNextApp.framework.dSYM's
Contents/Resources/DWARF/CmuxNextApp): a slice whose UUID it shares takes its
names, and it is ignored when absent or for another build. Xcode strips the
framework while it builds (STRIP_SWIFT_SYMBOLS, `strip -D -S -T` after
GenerateDSYMFile), before this script runs: -T removes every Swift name and
keeps the outlined and C names, so the map of nightly 4611085251001 named
388,720 functions and no Swift one, and every Swift frame of a hang record took
the name of the OUTLINED_FUNCTION_N or closure destructor before it. Its dSYM
(the same UUID) named 1,047,237, 658,523 of them Swift. An image that holds
Swift code (a __swift5_* section) whose map would name no Swift function
prints a warning that says so.

IMAGE is the binary that holds cmux NEXT's code: CmuxNextApp.framework behind
a stub executable (CMUX-629), or the executable of a static (live code) build;
scripts/strip-release-bundle.sh picks it. That image exports only the stub's
entry point (the static executable: nothing, -no_exported_symbols), so the
release strip removes every function name from it. The map keeps them for in-app
symbolication (hang records, exception traces): per slice, the LC_UUID and
the __TEXT,__text symbols as offsets from the __TEXT segment, sorted, named
as dladdr names them (without the leading underscore), then one entry with
an empty name at the end of __TEXT,__text: addresses past it (__stubs,
__objc_stubs) name no function.

Format, little-endian: b"CMXSYM2\\0", u32 slice count, then per slice the
16-byte UUID, u32 payload size and the payload as raw DEFLATE (what
Foundation's `.zlib` decompression reads): u32 symbol count, one unsigned
LEB128 offset delta per symbol, one byte per symbol (how many leading bytes
the name shares with the one before it, at most 255), then each name's
remaining bytes, each ending in NUL. A Rust legacy name's trailing
`17h<16 hex digits>E` hash (a `_ZN` name's last path component) is stored as
the single byte 0x01 and read back as `17h0000000000000000E` (the demangler prints no hash; the hashes were 4 MB of
bytes that do not compress). A name holding a 0x01 byte makes the whole file
the first format. The first format, b"CMXSYM1\\0", stored the names
whole, joined by NUL; the readers still take it. Shared prefixes and no
hashes make the map 1.9 MB where the whole names took 5.7 (cmux-tui) and 4.2
MB where they took 4.8 (the app), CMUX-570.

A second strip pass over the stripped executable leaves OUT as it is: OUT
already holds a map for every slice UUID (stripping keeps the UUID), and the
names left (such as __mh_execute_header) would replace it with almost none.
An executable with no such symbols also leaves OUT alone.
"""

from __future__ import annotations

import mmap
import os
import re
import struct
import sys
import tempfile
import zlib
from typing import Iterator

MH_MAGIC_64 = 0xFEEDFACF
V1, V2 = b"CMXSYM1\0", b"CMXSYM2\0"
FAT_MAGICS = {0xCAFEBABE: 20, 0xCAFEBABF: 32}  # fat_arch, fat_arch_64 sizes
LC_SEGMENT_64, LC_SYMTAB, LC_UUID = 0x19, 0x2, 0x1B
N_STAB, N_TYPE, N_SECT = 0xE0, 0x0E, 0x0E


def slices(data: bytes) -> list[bytes]:
    """The thin 64-bit Mach-O images in data; none when it is not Mach-O."""
    if len(data) < 32:
        return []
    (magic,) = struct.unpack_from(">I", data, 0)
    if magic not in FAT_MAGICS:
        return [data] if struct.unpack_from("<I", data, 0)[0] == MH_MAGIC_64 else []
    (count,) = struct.unpack_from(">I", data, 4)
    out = []
    for i in range(count):
        at = 8 + i * FAT_MAGICS[magic]
        if magic == 0xCAFEBABE:
            _, _, offset, size, _ = struct.unpack_from(">iiIII", data, at)
        else:
            _, _, offset, size, _, _ = struct.unpack_from(">iiQQII", data, at)
        out.append(data[offset:offset + size])
    return out


SWIFT_SECTION = re.compile(rb"__swift5_[a-z_]+")


def holds_swift(image: bytes) -> bool:
    """Whether a thin 64-bit Mach-O's load commands name a __swift5_* section (Swift code)."""
    magic, _, _, _, ncmds, sizeofcmds = struct.unpack_from("<IiiIII", image, 0)
    return magic == MH_MAGIC_64 and SWIFT_SECTION.search(image[32:32 + sizeofcmds]) is not None


def swift_names(symbols: list[tuple[int, str]]) -> int:
    """How many of a map's names are Swift (mangled `$s`, or `$S`/`_T0` of older compilers)."""
    return sum(name.startswith(("$s", "$S", "_T0")) for _, name in symbols)


def load_commands(image: bytes | mmap.mmap) -> Iterator[tuple[int, int]]:
    """Yield (command, offset) from a thin Mach-O header and its load commands."""
    if len(image) < 32:
        return
    magic, _, _, _, ncmds, sizeofcmds = struct.unpack_from("<IiiIII", image)
    end = 32 + sizeofcmds
    if magic != MH_MAGIC_64 or end > len(image):
        return
    at = 32
    for _ in range(ncmds):
        if at + 8 > end:
            return
        cmd, size = struct.unpack_from("<II", image, at)
        if size < (24 if cmd == LC_UUID else 8) or at + size > end:
            return
        yield cmd, at
        at += size


def functions(image: bytes) -> tuple[bytes, list[tuple[int, str]]] | None:
    """(UUID, [(offset from __TEXT, name)]) of a thin 64-bit Mach-O."""
    uuid = None
    text_vmaddr = None
    text_section = None
    text_start = None
    text_end = None
    sections = 0
    symtab = None
    for cmd, at in load_commands(image):
        if cmd == LC_UUID:
            uuid = image[at + 8:at + 24]
        elif cmd == LC_SEGMENT_64:
            segname = image[at + 8:at + 24].rstrip(b"\0")
            (vmaddr,) = struct.unpack_from("<Q", image, at + 24)
            (nsects,) = struct.unpack_from("<I", image, at + 64)
            if segname == b"__TEXT":
                text_vmaddr = vmaddr
            for s in range(nsects):
                sect = at + 72 + s * 80
                sections += 1
                if image[sect:sect + 16].rstrip(b"\0") == b"__text" and image[sect + 16:sect + 32].rstrip(b"\0") == b"__TEXT":
                    text_section = sections
                    sect_addr, sect_size = struct.unpack_from("<QQ", image, sect + 32)
                    text_start, text_end = sect_addr, sect_addr + sect_size
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", image, at + 8)
    if uuid is None or text_vmaddr is None or text_section is None or text_start is None or text_end is None or symtab is None:
        return None
    symoff, nsyms, stroff, strsize = symtab
    strings = image[stroff:stroff + strsize]
    found: dict[int, str] = {}
    for i in range(nsyms):
        strx, n_type, n_sect, _, value = struct.unpack_from("<IBBHQ", image, symoff + i * 16)
        if n_type & N_STAB or n_type & N_TYPE != N_SECT or n_sect != text_section:
            continue
        # The header symbol (__mh_execute_header, all a stripped executable keeps) sits
        # before __text: it names no function, and as the only entry it would name them all.
        if value < text_start:
            continue
        name = strings[strx:strings.index(b"\0", strx)].decode("utf-8", "replace")
        # Assembler temporaries name no function.
        if not name or name.startswith(("ltmp", "l_", "L")):
            continue
        # dladdr names drop the C prefix; so does the map.
        name = name[1:] if name.startswith("_") else name
        offset = value - text_vmaddr
        # Aliases at one address: the external (or first) name wins.
        if offset not in found or n_type & 0x01:
            found[offset] = name
    if found:
        # The end of __text: no function holds an address from here on.
        found[text_end - text_vmaddr] = ""
    return uuid, sorted(found.items())


def read_map(path: str) -> tuple[bytes, dict[bytes, slice]]:
    """Index complete compressed records by UUID in either map format."""
    try:
        with open(path, "rb") as f:
            blob = f.read()
    except OSError:
        return b"", {}
    if blob[:8] not in (V1, V2) or len(blob) < 12:
        return b"", {}
    (count,) = struct.unpack_from("<I", blob, 8)
    records, at = {}, 12
    for _ in range(count):
        if at + 20 > len(blob):
            return b"", {}
        (size,) = struct.unpack_from("<I", blob, at + 16)
        records[blob[at:at + 16]] = slice(at, at + 20 + size)
        at += 20 + size
    if at != len(blob) or len(records) != count:
        return b"", {}
    return blob, records


def write_map(out: str, blob: bytes | bytearray) -> None:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(out) or ".", prefix=".cmux-symbols-")
    with os.fdopen(fd, "wb") as f:
        f.write(blob)
    os.chmod(tmp, 0o644)
    os.replace(tmp, out)


def thin_uuid(executable: str) -> bytes | None:
    """Read just the load commands, even for an image with no symbol table."""
    with open(executable, "rb") as f:
        if os.fstat(f.fileno()).st_size < 32:
            return None
        with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as image:
            for cmd, at in load_commands(image):
                if cmd == LC_UUID:
                    return image[at + 8:at + 24]
    return None


def thin_map(executable: str, out: str) -> None:
    blob, records = read_map(out)
    if len(records) < 2:
        return
    uuid = thin_uuid(executable)
    if uuid in records:
        write_map(out, blob[:8] + struct.pack("<I", 1) + blob[records[uuid]])


HASH_MARK = b"\x01"
HASH = re.compile(rb"h[0-9a-f]{16}")


def rust_hash_at(name: bytes) -> int | None:
    """Where the `17h<16 hex>E` tail of a Rust legacy-mangled name starts, else None.

    Only `_ZN` (`__ZN` in a Mach-O string table) names whose last path component, right before
    the closing `E`, is the hash: a C++ name such as `_Z3fooN1A17h0123456789abcdefE` can hold
    the same bytes inside a parameter type, and is kept whole.
    """
    at = 3 if name.startswith(b"_ZN") else 4 if name.startswith(b"__ZN") else None
    while at is not None and at < len(name) and name[at:at + 1].isdigit():
        digits = at
        while name[digits:digits + 1].isdigit():
            digits += 1
        end = digits + int(name[at:digits])
        if end == len(name) - 1 and name[end:] == b"E":
            return at if name[at:digits] == b"17" and HASH.fullmatch(name[digits:end]) else None
        at = end
    return None


def names_block(names: list[bytes]) -> bytes:
    """The shared-prefix byte of every name, then every name's rest and a NUL.

    The caller writes the first format for names holding a NUL or the hash mark (v2_names)."""
    shared, rests, previous = bytearray(), bytearray(), b""
    for name in names:
        cut = rust_hash_at(name)
        if cut is not None:
            name = name[:cut] + HASH_MARK
        n = 0
        limit = min(len(name), len(previous), 255)
        while n < limit and name[n] == previous[n]:
            n += 1
        shared.append(n)
        rests += name[n:] + b"\0"
        previous = name
    return bytes(shared) + bytes(rests)


def v2_names(tables: list[tuple[bytes, list[tuple[int, str]]]]) -> bool:
    """Whether CMXSYM2 holds every name: one with a 0x01 byte (the hash mark) would read
    back changed, so the whole file takes the first format instead (cmux#52364 F4)."""
    return not any("\x01" in name or "\0" in name for _, symbols in tables for _, name in symbols)


def reads_v2(reader: str | None) -> bool:
    """Whether the binary that reads the map knows CMXSYM2: its reader keeps the magic's bytes
    in the binary (cmux-panic-log symbol_map.rs). The nightly can bundle a fallback cmux-tui
    client built before CMXSYM2 (app-bundle-cmux-tui-client.sh, TREE_FALLBACK); its map is
    written in the first format, which every reader takes."""
    if reader is None:
        return True
    try:
        with open(reader, "rb") as f:
            return V2 in f.read()
    except OSError:
        return False


def payload(symbols: list[tuple[int, str]], v2: bool) -> bytes:
    body = bytearray(struct.pack("<I", len(symbols)))
    previous = 0
    for offset, _ in symbols:
        delta, previous = offset - previous, offset
        while True:
            byte = delta & 0x7F
            delta >>= 7
            body.append(byte | (0x80 if delta else 0))
            if not delta:
                break
    names = [name.encode() for _, name in symbols]
    body += names_block(names) if v2 else b"\0".join(names)
    compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
    return compressor.compress(bytes(body)) + compressor.flush()


def main() -> int:
    args = sys.argv[1:]
    if args[:1] == ["--thin"]:
        thin_map(args[1], args[2])
        return 0
    reader = names_from = None
    while args[:1] in (["--reader"], ["--names-from"]):
        if args[0] == "--reader":
            reader = args[1]
        else:
            names_from = args[1]
        args = args[2:]
    executable, out = args[0], args[1]
    with open(executable, "rb") as f:
        data = f.read()
    images = slices(data)
    found = [t for t in (functions(s) for s in images) if t]
    if found and {uuid for uuid, _ in found} <= read_map(out)[1].keys():
        print(f"app symbol map: {out} already maps {executable}; unchanged")
        return 0
    dsym: dict[bytes, list[tuple[int, str]]] = {}
    if names_from and os.path.isfile(names_from):
        with open(names_from, "rb") as f:
            dsym = {uuid: symbols for uuid, symbols in (t for t in (functions(s) for s in slices(f.read())) if t)}
    from_dsym = 0
    for i, (uuid, symbols) in enumerate(found):
        if len(dsym.get(uuid, ())) > len(symbols):
            found[i], from_dsym = (uuid, dsym[uuid]), from_dsym + 1
    if names_from and not from_dsym:
        print(f"app symbol map: {names_from} names no slice of {executable} (absent, or another build's); the image's own names")
    swift = {uuid for s in images if holds_swift(s) for uuid in [(functions(s) or (None,))[0]] if uuid}
    for uuid, symbols in found:
        if uuid in swift and symbols and not swift_names(symbols):
            print(f"::warning title=app symbol map::{executable} (UUID {uuid.hex()}) holds Swift code but its map names no Swift function: "
                  "the image was stripped before the map (Xcode's STRIP_SWIFT_SYMBOLS); hang records would name its Swift frames "
                  "by the outlined function before them. Pass its dSYM binary as --names-from.")
    tables = [t for t in found if t[1]]
    if not tables:
        print(f"app symbol map: no function names in {executable}; {out} unchanged")
        return 0
    v2 = v2_names(tables) and reads_v2(reader)
    blob = bytearray((V2 if v2 else V1) + struct.pack("<I", len(tables)))
    count = 0
    for uuid, symbols in tables:
        packed = payload(symbols, v2)
        blob += uuid + struct.pack("<I", len(packed)) + packed
        count += len(symbols) - 1  # not the end-of-__text entry
    write_map(out, blob)
    swift_count = sum(swift_names(symbols) for _, symbols in tables)
    source = f", {from_dsym} slice(s) named from {names_from}" if from_dsym else ""
    print(f"app symbol map: {count} functions ({swift_count} Swift) in {len(tables)} slice(s){source}, "
          f"{len(blob) / 1048576:.2f} MiB ({blob[:7].decode()}) -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
