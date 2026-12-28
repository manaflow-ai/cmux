#!/usr/bin/env python3
"""Writes the app symbol map of a Mach-O image before the release strip.

    scripts/write-app-symbol-map.py [--reader BINARY] [--names-from DWARF] IMAGE OUT

--reader names the binary that reads OUT; OUT takes the highest format whose
magic the binary holds (CMXSYM3 > CMXSYM2 > CMXSYM1), so a fallback client
built before a newer format still gets a map it can read.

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

Format, little-endian: b"CMXSYM3\\0", u32 slice count, then per slice the
16-byte UUID, u32 payload size and the payload as XZ/LZMA2 (preset 8 extreme,
byte-aligned lc=4/lp=0/pb=0, adaptive dictionary up to 32 MiB; decoded by
Foundation's `.lzma` and macOS libcompression COMPRESSION_LZMA): u32
symbol count, one unsigned
LEB128 offset delta per symbol, one byte per symbol (how many leading bytes
the name shares with the one before it, at most 255), then each name's
remaining bytes, each ending in NUL. A Rust legacy name's trailing
`17h<16 hex digits>E` hash (a `_ZN` name's last path component) is stored as
the single byte 0x01 and read back as `17h0000000000000000E` (the demangler prints no hash; the hashes were 4 MB of
bytes that do not compress). A name holding a 0x01 byte makes the whole file
the first format. CMXSYM2 (b"CMXSYM2\\0") holds the same shared-prefix body
compressed with raw DEFLATE, and CMXSYM1 (b"CMXSYM1\\0") stores the names
whole, joined by NUL with raw DEFLATE; the readers still take all three.

A second strip pass over the stripped executable leaves OUT as it is: OUT
already holds a map for every slice UUID (stripping keeps the UUID), and the
names left (such as __mh_execute_header) would replace it with almost none.
An executable with no such symbols also leaves OUT alone.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import re
import struct
import sys
import lzma
import tempfile
import zlib

MH_MAGIC_64 = 0xFEEDFACF
V1, V2, V3 = b"CMXSYM1\0", b"CMXSYM2\0", b"CMXSYM3\0"
LZMA_PRESET = 8 | lzma.PRESET_EXTREME
LZMA_MIN_DICT_SIZE = 4096
LZMA_MAX_DICT_SIZE = 32 * 1024 * 1024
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


def functions(image: bytes) -> tuple[bytes, list[tuple[int, str]]] | None:
    """(UUID, [(offset from __TEXT, name)]) of a thin 64-bit Mach-O."""
    magic, _, _, _, ncmds = struct.unpack_from("<IiiII", image, 0)
    if magic != MH_MAGIC_64:
        return None
    uuid = None
    text_vmaddr = None
    text_section = None
    text_start = None
    text_end = None
    sections = 0
    symtab = None
    at = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", image, at)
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
        at += size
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


def mapped_uuids(path: str) -> set[bytes]:
    """The slice UUIDs of an existing map file; empty when there is none."""
    try:
        with open(path, "rb") as f:
            blob = f.read()
    except OSError:
        return set()
    if blob[:8] not in (V1, V2, V3) or len(blob) < 12:
        return set()
    (count,) = struct.unpack_from("<I", blob, 8)
    uuids, at = set(), 12
    for _ in range(count):
        if at + 20 > len(blob):
            return set()
        (size,) = struct.unpack_from("<I", blob, at + 16)
        uuids.add(blob[at:at + 16])
        at += 20 + size
    return uuids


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


def reader_version(reader: str | None) -> int:
    """Highest map format version the reader binary understands (3, 2, or 1).

    The reader keeps each supported magic's bytes in the binary (cmux-panic-log symbol_map.rs).
    When --reader is omitted (cmux-symbols.bin, read by AppSymbolMap built from the same commit),
    the newest format (CMXSYM3) is used. A nightly fallback cmux-tui client built before CMXSYM3
    or CMXSYM2 gets the highest format it carries."""
    if reader is None:
        return 3
    try:
        with open(reader, "rb") as f:
            raw = f.read()
    except OSError:
        return 1
    if V3 in raw:
        return 3
    if V2 in raw:
        return 2
    return 1


def lzma2_filters(raw_len: int) -> list[dict[str, int]]:
    """Tuned LZMA2 filter for byte-aligned mangled symbol tables (lc=4, lp=0, pb=0)
    with a power-of-two dictionary capped at 32 MiB so small fixtures allocate 4 KiB
    while full ~30 MiB symbol tables match across their entire length."""
    if raw_len <= LZMA_MIN_DICT_SIZE:
        dict_size = LZMA_MIN_DICT_SIZE
    else:
        dict_size = min(LZMA_MAX_DICT_SIZE, 1 << (raw_len - 1).bit_length())
    return [{
        "id": lzma.FILTER_LZMA2,
        "preset": LZMA_PRESET,
        "dict_size": dict_size,
        "lc": 4,
        "lp": 0,
        "pb": 0,
    }]


def payload(symbols: list[tuple[int, str]], version: int) -> bytes:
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
    body += names_block(names) if version >= 2 else b"\0".join(names)
    if version == 3:
        raw = bytes(body)
        return lzma.compress(raw, format=lzma.FORMAT_XZ, filters=lzma2_filters(len(raw)))
    compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
    return compressor.compress(bytes(body)) + compressor.flush()


def main() -> int:
    args = sys.argv[1:]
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
    if found and {uuid for uuid, _ in found} <= mapped_uuids(out):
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
    version = reader_version(reader) if v2_names(tables) else 1
    magic = {1: V1, 2: V2, 3: V3}[version]
    blob = bytearray(magic + struct.pack("<I", len(tables)))
    count = 0
    if len(tables) > 1:
        with ThreadPoolExecutor(max_workers=min(len(tables), 4)) as pool:
            packed_slices = list(pool.map(lambda item: payload(item[1], version), tables))
    else:
        packed_slices = [payload(symbols, version) for _, symbols in tables]
    for (uuid, symbols), packed in zip(tables, packed_slices):
        blob += uuid + struct.pack("<I", len(packed)) + packed
        count += len(symbols) - 1  # not the end-of-__text entry
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(out) or ".", prefix=".cmux-symbols-")
    with os.fdopen(fd, "wb") as f:
        f.write(blob)
    os.chmod(tmp, 0o644)
    os.replace(tmp, out)
    swift_count = sum(swift_names(symbols) for _, symbols in tables)
    source = f", {from_dsym} slice(s) named from {names_from}" if from_dsym else ""
    print(f"app symbol map: {count} functions ({swift_count} Swift) in {len(tables)} slice(s){source}, "
          f"{len(blob) / 1048576:.2f} MiB ({blob[:7].decode()}) -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
