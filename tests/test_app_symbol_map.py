#!/usr/bin/env python3
"""The release strip keeps cmux's function names in an app symbol map.

The cmux NEXT code image (CmuxNextApp.framework behind a stub executable,
CMUX-629; the executable itself in a static live code build) exports only the
stub's entry point, and the release strip then removes every name from it. Before stripping,
scripts/strip-release-bundle.sh writes Contents/Resources/cmux-symbols.bin:
per slice, the LC_UUID and the __TEXT,__text functions as offsets from the
image's __TEXT segment, so hang records and exception traces still name app
frames. The map ends with an unnamed entry at the end of __text, so an
address past the last function (__stubs, __objc_stubs) names no function.
A second strip pass over the stripped executable keeps the map.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
import lzma
import unittest
import uuid
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STRIP = ROOT / "scripts/strip-release-bundle.sh"
TEXT_VMADDR = 0x1_0000_0000
SLICE_UUID = uuid.UUID("0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0")


def macho(symbols: list[tuple[str, int, int, int]], slice_uuid: uuid.UUID = SLICE_UUID, swift: bool = False) -> bytes:
    """A thin arm64 MH_EXECUTE: __TEXT (one __text section, then __swift5_types when swift), LC_UUID, LC_SYMTAB.
    symbols: (name, n_type, n_sect, n_value)."""
    strtab = b"\x00"
    nlist = b""
    for name, n_type, n_sect, n_value in symbols:
        nlist += struct.pack("<IBBHQ", len(strtab), n_type, n_sect, 0, n_value)
        strtab += name.encode() + b"\x00"
    section = struct.pack("<16s16sQQIIIIIIII", b"__text", b"__TEXT", TEXT_VMADDR + 0x1000, 0x1000,
                          0x1000, 4, 0, 0, 0x80000400, 0, 0, 0)
    if swift:
        section += struct.pack("<16s16sQQIIIIIIII", b"__swift5_types", b"__TEXT", TEXT_VMADDR + 0x2000, 0,
                               0x2000, 2, 0, 0, 0, 0, 0, 0)
    segment = struct.pack("<II16sQQQQiiII", 0x19, 72 + len(section), b"__TEXT", TEXT_VMADDR, 0x2000,
                          0, 0x2000, 5, 5, len(section) // 80, 0) + section
    uuid_cmd = struct.pack("<II16s", 0x1B, 24, slice_uuid.bytes)
    commands = segment + uuid_cmd
    header_size = 32 + len(commands) + 24
    symoff = header_size
    stroff = symoff + len(nlist)
    symtab = struct.pack("<IIIIII", 0x2, 24, symoff, len(symbols), stroff, len(strtab))
    commands += symtab
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 3, len(commands), 0x200085, 0)
    return header + commands + nlist + strtab


def expand_names(block: bytes, count: int) -> list[bytes]:
    """The names of a CMXSYM2 block; a legacy Rust hash reads back as 16 zeros."""
    shared, rests = block[:count], block[count:].split(b"\0")
    names, previous = [], b""
    for n, rest in zip(shared, rests):
        previous = previous[:n] + rest
        names.append(previous[:-1] + b"17h0000000000000000E" if previous[-1:] == b"\x01" else previous)
    return names


def read_map(path: Path, magic: bytes = b"CMXSYM3\x00") -> dict[uuid.UUID, list[tuple[int, str]]]:
    data = path.read_bytes()
    assert data[:8] == magic, data[:8]
    (count,) = struct.unpack_from("<I", data, 8)
    pos = 12
    slices = {}
    for _ in range(count):
        key = uuid.UUID(bytes=data[pos:pos + 16])
        (size,) = struct.unpack_from("<I", data, pos + 16)
        raw_payload = data[pos + 20:pos + 20 + size]
        payload = lzma.decompress(raw_payload) if magic == b"CMXSYM3\x00" else zlib.decompress(raw_payload, -15)
        pos += 20 + size
        (n,) = struct.unpack_from("<I", payload, 0)
        cursor, offsets, offset = 4, [], 0
        for _ in range(n):
            shift = delta = 0
            while True:
                byte = payload[cursor]
                cursor += 1
                delta |= (byte & 0x7F) << shift
                shift += 7
                if byte < 0x80:
                    break
            offset += delta
            offsets.append(offset)
        if magic in (b"CMXSYM2\x00", b"CMXSYM3\x00"):
            names = [name.decode() for name in expand_names(payload[cursor:], n)]
        else:
            names = payload[cursor:].decode().split("\x00")
        slices[key] = list(zip(offsets, names))
    return slices


def function_at(symbols: list[tuple[int, str]], offset: int) -> tuple[str, int] | None:
    """What AppSymbolMap.function(at:) answers: the last entry starting at or
    before offset, nil before the first or on an unnamed entry."""
    held = [(start, name) for start, name in symbols if start <= offset]
    if not held or not held[-1][1]:
        return None
    start, name = held[-1]
    return name, offset - start


class AppSymbolMapTest(unittest.TestCase):
    def strip(self, app: Path) -> None:
        tools = app.parent / "tools"
        tools.mkdir(exist_ok=True)
        (tools / "strip").write_text("#!/bin/sh\nexit 0\n")
        (tools / "file").write_text('#!/bin/sh\nprintf "%s: Mach-O 64-bit executable arm64\\n" "$1"\n')
        for tool in tools.iterdir():
            tool.chmod(0o755)
        env = dict(os.environ, CMUX_STRIP_TOOL=str(tools / "strip"), CMUX_FILE_TOOL=str(tools / "file"))
        subprocess.run(["bash", str(STRIP), str(app)], check=True, env=env, capture_output=True)

    def test_release_strip_writes_the_main_executable_symbol_map(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir()
            exe = app / "Contents/MacOS/cmux"
            exe.write_bytes(macho([
                ("_$s4cmux3AppV3runyyF", 0x0E, 1, TEXT_VMADDR + 0x1000),  # local, as -no_exported_symbols leaves it
                ("_main", 0x0F, 1, TEXT_VMADDR + 0x1400),                 # external
                ("ltmp0", 0x0E, 1, TEXT_VMADDR + 0x1000),                 # assembler temporary
                ("_OBJC_CLASS_$_Data", 0x0E, 2, TEXT_VMADDR + 0x1800),    # not in __TEXT,__text
                ("/src/App.swift", 0x64, 0, 0),                           # debug stab
            ]))
            exe.chmod(0o755)
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-symbols.bin")
            # __text spans 0x1000..0x2000; the unnamed entry marks its end.
            self.assertEqual(symbols, {SLICE_UUID: [(0x1000, "$s4cmux3AppV3runyyF"), (0x1400, "main"), (0x2000, "")]})
            table = symbols[SLICE_UUID]
            self.assertEqual(function_at(table, 0x1fff), ("main", 0xbff))
            self.assertIsNone(function_at(table, 0x2000))  # a stub after __text
            self.assertIsNone(function_at(table, 0x2400))
            self.assertIsNone(function_at(table, 0xfff))

            # The second strip pass (nightly nn-strip-again) sees the stripped
            # executable, same UUID, where only __mh_execute_header is left in
            # __TEXT,__text. It keeps the map.
            before = (app / "Contents/Resources/cmux-symbols.bin").read_bytes()
            exe.write_bytes(macho([("__mh_execute_header", 0x0F, 1, TEXT_VMADDR)]))
            self.strip(app)
            self.assertEqual((app / "Contents/Resources/cmux-symbols.bin").read_bytes(), before)

    def test_release_strip_writes_the_rust_binary_symbol_map(self):
        # bin/cmux (cmux-tui) is stripped fully too: its global Rust names go to
        # Resources/cmux-tui-symbols.bin first, which cmux-panic-log reads.
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/Resources/bin").mkdir(parents=True)
            exe = app / "Contents/Resources/bin/cmux"
            # The client reads CMXSYM3: its reader holds the magic (cmux-panic-log symbol_map.rs).
            exe.write_bytes(macho([
                ("__ZN5tokio7runtime4park17h0123456789abcdefE", 0x0F, 1, TEXT_VMADDR + 0x1000),  # global, kept by -S -x before
                ("__ZN8cmux_tui4main17hfedcba9876543210E", 0x0F, 1, TEXT_VMADDR + 0x1200),
            ]) + b"CMXSYM3\x00")
            exe.chmod(0o755)
            (app / "Contents/Resources/bin/acpmux").symlink_to("cmux")
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-tui-symbols.bin")
            self.assertEqual(symbols, {SLICE_UUID: [
                (0x1000, "_ZN5tokio7runtime4park17h0000000000000000E"),
                (0x1200, "_ZN8cmux_tui4main17h0000000000000000E"),
                (0x2000, ""),
            ]})
            self.assertFalse((app / "Contents/Resources/cmux-symbols.bin").exists())

            # The second pass (after the client is bundled) keeps the map of the stripped binary.
            before = (app / "Contents/Resources/cmux-tui-symbols.bin").read_bytes()
            exe.write_bytes(macho([("__mh_execute_header", 0x0F, 1, TEXT_VMADDR)]))
            self.strip(app)
            self.assertEqual((app / "Contents/Resources/cmux-tui-symbols.bin").read_bytes(), before)

            # A binary that arrives stripped, with no map yet, gets none: the header symbol
            # is not a function, and as the only entry it would name every frame.
            (app / "Contents/Resources/cmux-tui-symbols.bin").unlink()
            self.strip(app)
            self.assertFalse((app / "Contents/Resources/cmux-tui-symbols.bin").exists())

    def test_a_client_older_than_cmxsym3_gets_a_cmxsym2_map(self):
        # A fallback tree's client built before CMXSYM3 carries CMXSYM2 (not CMXSYM3),
        # so its map stays raw-DEFLATE CMXSYM2.
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/Resources/bin").mkdir(parents=True)
            exe = app / "Contents/Resources/bin/cmux"
            exe.write_bytes(macho([("__ZN8cmux_tui4main17hfedcba9876543210E", 0x0F, 1, TEXT_VMADDR + 0x1200)])
                            + b"CMXSYM2\x00")
            exe.chmod(0o755)
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-tui-symbols.bin", b"CMXSYM2\x00")
            self.assertEqual(symbols, {SLICE_UUID: [
                (0x1200, "_ZN8cmux_tui4main17h0000000000000000E"),
                (0x2000, ""),
            ]})

    def test_a_client_older_than_cmxsym2_gets_a_cmxsym1_map(self):
        # cmux#52364 F1: a nightly can bundle a fallback tree's client built before CMXSYM2;
        # its reader takes only CMXSYM1, so its map keeps whole names (hashes too).
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/Resources/bin").mkdir(parents=True)
            exe = app / "Contents/Resources/bin/cmux"
            exe.write_bytes(macho([("__ZN8cmux_tui4main17hfedcba9876543210E", 0x0F, 1, TEXT_VMADDR + 0x1200)])
                            + b"CMXSYM1\x00")
            exe.chmod(0o755)
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-tui-symbols.bin", b"CMXSYM1\x00")
            self.assertEqual(symbols, {SLICE_UUID: [(0x1200, "_ZN8cmux_tui4main17hfedcba9876543210E"), (0x2000, "")]})

    def test_only_a_rust_legacy_hash_is_cut(self):
        # cmux#52364 F3: `17h<16 hex>E` inside a C++ name, before a Rust name's last component,
        # or with a suffix after it is part of the name and is kept.
        kept = [
            "_Z3fooN1A17h0123456789abcdefE",
            "_ZN1A17h0123456789abcdefE3fooE",
            "_ZN4core3ptr17h0123456789abcdefE.llvm.42",
            "_ZN4core3ptr17h0123456789ABCDEFE",
            "_ZN4core3ptr17g0123456789abcdefE",
            "_ZN4core3ptr17h0123456789abcdeE",
            "foo17h0123456789abcdefE",
        ]
        names = kept + ["_ZN4core3ptr13drop_in_place17h0123456789abcdefE"]
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir()
            exe = app / "Contents/MacOS/cmux"
            exe.write_bytes(macho([("_" + name, 0x0F, 1, TEXT_VMADDR + 0x1000 + 0x10 * i) for i, name in enumerate(names)]))
            exe.chmod(0o755)
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-symbols.bin")
            self.assertEqual([name for _, name in symbols[SLICE_UUID]],
                             kept + ["_ZN4core3ptr13drop_in_place17h0000000000000000E", ""])

    def test_a_name_with_the_hash_mark_byte_falls_back_to_cmxsym1(self):
        # cmux#52364 F4: 0x01 is CMXSYM2's hash mark; a name holding one keeps the strip going
        # and the whole file takes CMXSYM1, every name whole.
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir()
            exe = app / "Contents/MacOS/cmux"
            exe.write_bytes(macho([
                ("_odd\x01", 0x0F, 1, TEXT_VMADDR + 0x1000),
                ("__ZN4cmux4main17h0123456789abcdefE", 0x0F, 1, TEXT_VMADDR + 0x1200),
            ]))
            exe.chmod(0o755)
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-symbols.bin", b"CMXSYM1\x00")
            self.assertEqual(symbols, {SLICE_UUID: [
                (0x1000, "odd\x01"), (0x1200, "_ZN4cmux4main17h0123456789abcdefE"), (0x2000, ""),
            ]})

    def test_release_strip_maps_the_framework_behind_the_stub(self):
        # CMUX-629: the code is CmuxNextApp.framework; the stub executable has only main.
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir()
            stub = app / "Contents/MacOS/cmux"
            stub.write_bytes(macho([("_main", 0x0F, 1, TEXT_VMADDR + 0x1000)],
                                   uuid.UUID("11111111-2222-3333-4444-555555555555")))
            stub.chmod(0o755)
            fw = app / "Contents/Frameworks/CmuxNextApp.framework"
            (fw / "Versions/A").mkdir(parents=True)
            code = fw / "Versions/A/CmuxNextApp"
            code.write_bytes(macho([("_$s4cmux3AppV3runyyF", 0x0E, 1, TEXT_VMADDR + 0x1000)]))
            code.chmod(0o755)
            (fw / "Versions/Current").symlink_to("A")
            (fw / "CmuxNextApp").symlink_to("Versions/Current/CmuxNextApp")
            self.strip(app)
            symbols = read_map(app / "Contents/Resources/cmux-symbols.bin")
            self.assertEqual(symbols, {SLICE_UUID: [(0x1000, "$s4cmux3AppV3runyyF"), (0x2000, "")]})

    def test_the_map_takes_the_framework_s_swift_names_from_its_dsym(self):
        # Xcode strips the framework's Swift names as it builds it (STRIP_SWIFT_SYMBOLS,
        # `strip -D -S -T`), before the release strip: only outlined and C names are left,
        # and nightly 4611085251001's hang records named every Swift frame by the
        # OUTLINED_FUNCTION_N before it. The dSYM beside the app (same UUID) keeps them.
        with tempfile.TemporaryDirectory() as tmp:
            products = Path(tmp)
            app = products / "cmux.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Resources").mkdir()
            stub = app / "Contents/MacOS/cmux"
            stub.write_bytes(macho([("_main", 0x0F, 1, TEXT_VMADDR + 0x1000)], uuid.UUID("11111111-2222-3333-4444-555555555555")))
            stub.chmod(0o755)
            code = app / "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp"
            code.parent.mkdir(parents=True)
            stripped = [("_OUTLINED_FUNCTION_66", 0x0E, 1, TEXT_VMADDR + 0x1100), ("_swift_task_run", 0x0E, 1, TEXT_VMADDR + 0x1800)]
            code.write_bytes(macho(stripped, swift=True))
            code.chmod(0o755)
            full = stripped + [("_$s11CmuxNextApp15MachineRegistryC6daemon6forTabyF", 0x0E, 1, TEXT_VMADDR + 0x1000),
                               ("_$s11CmuxNextApp15MachineRegistryC13remoteDaemonsvg", 0x1E, 1, TEXT_VMADDR + 0x1200)]
            dsym = products / "CmuxNextApp.framework.dSYM/Contents/Resources/DWARF/CmuxNextApp"
            dsym.parent.mkdir(parents=True)

            def run() -> str:
                (app / "Contents/Resources/cmux-symbols.bin").unlink(missing_ok=True)
                tools = products / "tools"
                tools.mkdir(exist_ok=True)
                (tools / "strip").write_text("#!/bin/sh\nexit 0\n")
                (tools / "file").write_text('#!/bin/sh\nprintf "%s: Mach-O 64-bit executable arm64\\n" "$1"\n')
                for tool in tools.iterdir():
                    tool.chmod(0o755)
                env = dict(os.environ, CMUX_STRIP_TOOL=str(tools / "strip"), CMUX_FILE_TOOL=str(tools / "file"))
                return subprocess.run(["bash", str(STRIP), str(app)], check=True, env=env, capture_output=True, text=True).stdout

            # Another build's dSYM (another UUID) names nothing here: the framework's own
            # names, and a warning that its Swift code went unnamed.
            dsym.write_bytes(macho(full, uuid.UUID("99999999-2222-3333-4444-555555555555"), swift=True))
            out = run()
            self.assertIn("holds Swift code but its map names no Swift function", out)
            self.assertEqual(read_map(app / "Contents/Resources/cmux-symbols.bin")[SLICE_UUID],
                             [(0x1100, "OUTLINED_FUNCTION_66"), (0x1800, "swift_task_run"), (0x2000, "")])

            dsym.write_bytes(macho(full, swift=True))
            out = run()
            self.assertNotIn("::warning", out)
            self.assertIn("(2 Swift)", out)
            table = read_map(app / "Contents/Resources/cmux-symbols.bin")[SLICE_UUID]
            self.assertEqual(table, [(0x1000, "$s11CmuxNextApp15MachineRegistryC6daemon6forTabyF"), (0x1100, "OUTLINED_FUNCTION_66"),
                                     (0x1200, "$s11CmuxNextApp15MachineRegistryC13remoteDaemonsvg"), (0x1800, "swift_task_run"), (0x2000, "")])
            # A frame inside remoteDaemons is named for it, not for the outlined function before it.
            self.assertEqual(function_at(table, 0x1240), ("$s11CmuxNextApp15MachineRegistryC13remoteDaemonsvg", 0x40))


    def test_cmxsym3_tuned_lzma2_filters_and_apple_libcompression(self):
        import ctypes
        import importlib.util
        import sys

        spec = importlib.util.spec_from_file_location("_write_app_symbol_map", str(STRIP.with_name('write-app-symbol-map.py')))
        self.assertIsNotNone(spec)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # Adaptive dictionary sizing: 4 KiB floor, power-of-two scaling, 32 MiB cap.
        self.assertEqual(mod.lzma2_filters(0)[0]["dict_size"], 4096)
        self.assertEqual(mod.lzma2_filters(200)[0]["dict_size"], 4096)
        self.assertEqual(mod.lzma2_filters(4097)[0]["dict_size"], 8192)
        self.assertEqual(mod.lzma2_filters(30 * 1024 * 1024)[0]["dict_size"], 32 * 1024 * 1024)
        self.assertEqual(mod.lzma2_filters(80 * 1024 * 1024)[0]["dict_size"], 32 * 1024 * 1024)
        self.assertEqual(
            (mod.lzma2_filters(1024)[0]["lc"], mod.lzma2_filters(1024)[0]["lp"], mod.lzma2_filters(1024)[0]["pb"]),
            (4, 0, 0),
        )

        # Verify Apple libcompression COMPRESSION_LZMA decodes tuned CMXSYM3 streams on macOS.
        symbols = [(0x1000 + i * 16, f"$s11CmuxNextApp10ControllerC6method{i:04d}yyF") for i in range(500)] + [(0x9000, "")]
        packed = mod.payload(symbols, 3)
        expected = lzma.decompress(packed)
        if sys.platform == "darwin":
            lib = ctypes.CDLL("/usr/lib/libcompression.dylib")
            lib.compression_decode_buffer.argtypes = [
                ctypes.c_void_p, ctypes.c_size_t,
                ctypes.c_void_p, ctypes.c_size_t,
                ctypes.c_void_p, ctypes.c_int,
            ]
            lib.compression_decode_buffer.restype = ctypes.c_size_t
            dst = ctypes.create_string_buffer(len(expected) + 1024)
            written = lib.compression_decode_buffer(dst, len(dst), packed, len(packed), None, 0x306)
            self.assertEqual(written, len(expected))
            self.assertEqual(dst.raw[:written], expected)


if __name__ == "__main__":
    unittest.main()
