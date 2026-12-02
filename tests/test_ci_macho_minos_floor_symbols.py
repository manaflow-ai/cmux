#!/usr/bin/env python3
"""scripts/ci/macho_minos.py fails a bundle that strong-imports a Swift symbol its macOS floor does not export.

A NEXT nightly (build 4690968277401, from 898dc173 #66627) called os.Logger.isEnabled(type:). MacOSX27.sdk declares
it with Logger's macOS 11 availability, so the compiler took it, but libswiftos exports it only on newer systems:
dyld stopped the app before main on macOS 15 ("Symbol not found: _$s2os6LoggerV9isEnabled..."). Each case builds a
real thin arm64 Mach-O with one chained-fixup import (the layout ld64 writes for a macOS 14 target) and runs the
script's `scan` on a bundle holding it, against a floor export list made the way `exports` makes it.
"""
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/macho_minos.py"
FLOOR_15 = ROOT / "scripts/ci/macos-floor/swift-exports-15.bin"
sys.path.insert(0, str(SCRIPT.parent))
import macho_minos  # noqa: E402

LOGGER_IS_ENABLED = "_$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF"
LOGGER_INIT = "_$s2os6LoggerV9subsystem8categoryACSS_SStcfC"
LIBSWIFTOS = "/usr/lib/swift/libswiftos.dylib"


def dylib_command(cmd: int, name: str) -> bytes:
    raw = name.encode() + b"\0"
    raw += b"\0" * (-(24 + len(raw)) % 8)
    return struct.pack("<IIIIII", cmd, 24 + len(raw), 24, 2, 0x10000, 0x10000) + raw


def macho(symbol: str, weak_import: bool = False, weak_library: bool = False) -> bytes:
    """A thin arm64 dylib: LC_BUILD_VERSION macOS 14.0, libswiftos as ordinal 1, and one chained-fixup import."""
    names = b"\0" + symbol.encode() + b"\0"
    header_size = 28
    imports_offset = header_size
    symbols_offset = imports_offset + 4
    fixups = struct.pack("<7I", 0, 0, imports_offset, symbols_offset, 1, 1, 0)
    fixups += struct.pack("<I", 1 | (int(weak_import) << 8) | (1 << 9)) + names
    fixups += b"\0" * (-len(fixups) % 8)
    commands = [
        struct.pack("<IIIIII", 0x32, 24, 1, 0x0E0000, 0x1B0200, 0),  # LC_BUILD_VERSION macOS, minos 14.0, sdk 27.2
        dylib_command(0x18 | 0x80000000 if weak_library else 0x0C, LIBSWIFTOS),
    ]
    sizeofcmds = sum(len(c) for c in commands) + 16
    fixups_at = 32 + sizeofcmds
    commands.append(struct.pack("<IIII", 0x34 | 0x80000000, 16, fixups_at, len(fixups)))
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, len(commands), sizeofcmds, 0, 0)
    return header + b"".join(commands) + fixups


class FloorSymbolsTest(unittest.TestCase):
    def scan(self, binary: bytes, floor_symbols: list[str]) -> subprocess.CompletedProcess:
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        app = tmp / "Probe.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(
            b'<?xml version="1.0"?><plist version="1.0"><dict><key>LSMinimumSystemVersion</key><string>14.0</string></dict></plist>')
        (app / "Contents/MacOS/probe").write_bytes(binary)
        floor = tmp / "floor"
        floor.mkdir()
        (floor / "swift-exports-14.bin").write_bytes(b"".join(sorted(macho_minos.symbol_hash(s) for s in floor_symbols)))
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "scan", str(app), "--exports-dir", str(floor)],
                              capture_output=True, text=True)

    def test_a_strong_import_the_floor_lacks_fails_and_names_it(self):
        run = self.scan(macho(LOGGER_IS_ENABLED), [LOGGER_INIT])
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(LOGGER_IS_ENABLED, run.stdout)
        self.assertIn(LIBSWIFTOS, run.stdout)

    def test_an_import_the_floor_exports_passes(self):
        run = self.scan(macho(LOGGER_INIT), [LOGGER_INIT])
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_a_weak_import_passes(self):
        """What `if #available` compiles to: dyld binds it to null on an older system."""
        self.assertEqual(self.scan(macho(LOGGER_IS_ENABLED, weak_import=True), [LOGGER_INIT]).returncode, 0)
        self.assertEqual(self.scan(macho(LOGGER_IS_ENABLED, weak_library=True), [LOGGER_INIT]).returncode, 0)

    def test_no_list_for_the_floor_is_a_usage_error(self):
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        app = tmp / "Probe.app"
        (app / "Contents").mkdir(parents=True)
        run = subprocess.run([sys.executable, "-I", str(SCRIPT), "scan", str(app), "--floor", "13.0",
                              "--exports-dir", str(tmp)], capture_output=True, text=True)
        self.assertEqual(run.returncode, 2, run.stdout + run.stderr)

    def test_the_checked_in_list_lacks_logger_is_enabled(self):
        """The 14.0 floor is checked against the list made on macOS 15.7.4 by `macho_minos.py exports` (CI has no macOS
        14 runner): it has Logger but not isEnabled(type:)."""
        self.assertEqual(macho_minos.floor_list("14.0"), FLOOR_15)
        exports = macho_minos.load_floor_exports("14.0")
        self.assertIsNotNone(exports, FLOOR_15)
        self.assertIn(macho_minos.symbol_hash(LOGGER_INIT), exports)
        self.assertNotIn(macho_minos.symbol_hash(LOGGER_IS_ENABLED), exports)


if __name__ == "__main__":
    unittest.main()
