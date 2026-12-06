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
FLOOR_14 = ROOT / "scripts/ci/macos-floor/swift-exports-14.bin"
FLOOR_15 = ROOT / "scripts/ci/macos-floor/swift-exports-15.bin"
FULL_14_0 = ROOT / "scripts/ci/macos-floor/exports-14.0.bin"
sys.path.insert(0, str(SCRIPT.parent))
import macho_minos  # noqa: E402

LOGGER_IS_ENABLED = "_$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF"
LOGGER_INIT = "_$s2os6LoggerV9subsystem8categoryACSS_SStcfC"
LIBSWIFTOS = "/usr/lib/swift/libswiftos.dylib"
# MutableCollection.moveSubranges(_:to:) with RangeSet: libswiftCore exports it from macOS 15 (Swift 6), not on 14.
MOVE_SUBRANGES = "_$sSMsE13moveSubranges_2toSny5IndexQzGs8RangeSetVyADG_ADtF"
LIBSYSTEM = "/usr/lib/libSystem.B.dylib"
# libproc's audit-token signal: libproc.h declares it with no availability, and macOS 14.0 (23A339) does not export
# it. cmux-tui's process scope (dda8c8f2a52a) imported it lazily, so the daemon stopped with "Symbol not found" the
# first time a journal hook's scope ended on 14.0.
AUDIT_TOKEN_SIGNAL = "_proc_signal_with_audittoken"
NEW_FRAMEWORK = "/System/Library/Frameworks/Newer.framework/Versions/A/Newer"


def dylib_command(cmd: int, name: str) -> bytes:
    raw = name.encode() + b"\0"
    raw += b"\0" * (-(24 + len(raw)) % 8)
    return struct.pack("<IIIIII", cmd, 24 + len(raw), 24, 2, 0x10000, 0x10000) + raw


def macho(symbol: str, weak_import: bool = False, weak_library: bool = False, library: str = LIBSWIFTOS) -> bytes:
    """A thin arm64 dylib: LC_BUILD_VERSION macOS 14.0, library (libswiftos) as ordinal 1, and one chained-fixup
    import."""
    names = b"\0" + symbol.encode() + b"\0"
    header_size = 28
    imports_offset = header_size
    symbols_offset = imports_offset + 4
    fixups = struct.pack("<7I", 0, 0, imports_offset, symbols_offset, 1, 1, 0)
    fixups += struct.pack("<I", 1 | (int(weak_import) << 8) | (1 << 9)) + names
    fixups += b"\0" * (-len(fixups) % 8)
    commands = [
        struct.pack("<IIIIII", 0x32, 24, 1, 0x0E0000, 0x1B0200, 0),  # LC_BUILD_VERSION macOS, minos 14.0, sdk 27.2
        dylib_command(0x18 | 0x80000000 if weak_library else 0x0C, library),
    ]
    sizeofcmds = sum(len(c) for c in commands) + 16
    fixups_at = 32 + sizeofcmds
    commands.append(struct.pack("<IIII", 0x34 | 0x80000000, 16, fixups_at, len(fixups)))
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 6, len(commands), sizeofcmds, 0, 0)
    return header + b"".join(commands) + fixups


class FloorSymbolsTest(unittest.TestCase):
    def scan(self, binary: bytes, floor_symbols: list[str] | None = None, exports_dir: Path | None = None) -> subprocess.CompletedProcess:
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        app = tmp / "Probe.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(
            b'<?xml version="1.0"?><plist version="1.0"><dict><key>LSMinimumSystemVersion</key><string>14.0</string></dict></plist>')
        (app / "Contents/MacOS/probe").write_bytes(binary)
        floor = exports_dir
        if floor is None:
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
        """The 14.0 floor is checked against the list made on macOS 14.8.7 by `macho_minos.py exports` (a macOS 14
        VM): it has Logger but not isEnabled(type:)."""
        self.assertEqual(macho_minos.floor_list("14.0"), FLOOR_14)
        exports = macho_minos.load_floor_exports("14.0")
        self.assertIsNotNone(exports, FLOOR_14)
        self.assertIn(macho_minos.symbol_hash(LOGGER_INIT), exports)
        self.assertNotIn(macho_minos.symbol_hash(LOGGER_IS_ENABLED), exports)

    def test_a_symbol_new_in_macos_15_fails_the_14_floor(self):
        """The class the macOS 15 list could not catch: a Swift symbol that macOS 15 adds. macOS 15's own list has
        it, so a scan against that list passes; the checked-in list for the 14.0 floor fails it and names it."""
        floor15 = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (floor15 / "swift-exports-15.bin").write_bytes(FLOOR_15.read_bytes())
        self.assertEqual(self.scan(macho(MOVE_SUBRANGES), exports_dir=floor15).returncode, 0)
        run = self.scan(macho(MOVE_SUBRANGES), exports_dir=FLOOR_14.parent)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(MOVE_SUBRANGES, run.stdout)
        self.assertIn("exports-14.0.bin", run.stdout)


def full_list(directory: Path, version: str, symbols: list[str], present: list[str], absent: list[str] = ()) -> None:
    """A full floor list as `exports --dump` writes it."""
    (directory / f"exports-{version}.bin").write_bytes(b"".join(sorted(macho_minos.symbol_hash(s) for s in symbols)))
    (directory / f"exports-{version}.json").write_text(macho_minos.json.dumps(
        {"product_version": version, "libraries_present": present, "libraries_absent": list(absent)}))


class FullFloorListTest(unittest.TestCase):
    """Full lists (exports-<version>.bin): every symbol of every library the app links, made in a VM of the exact
    floor release, so a C function or an Objective-C class the SDK declares with no availability is checked too."""

    scan = FloorSymbolsTest.scan

    def tmpdir(self) -> Path:
        return Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_the_14_0_list_fails_the_audit_token_signal_and_passes_kill(self):
        self.assertEqual(macho_minos.full_floor_list("14.0"), FULL_14_0)
        run = self.scan(macho(AUDIT_TOKEN_SIGNAL, library=LIBSYSTEM), exports_dir=FULL_14_0.parent)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(AUDIT_TOKEN_SIGNAL, run.stdout)
        self.assertIn("lazy bind", run.stdout)
        run = self.scan(macho("_kill", library=LIBSYSTEM), exports_dir=FULL_14_0.parent)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(self.scan(macho(AUDIT_TOKEN_SIGNAL, weak_import=True, library=LIBSYSTEM),
                                   exports_dir=FULL_14_0.parent).returncode, 0)

    def test_a_list_above_the_floor_never_stands_in_for_it(self):
        lists = self.tmpdir()
        full_list(lists, "14.4", [AUDIT_TOKEN_SIGNAL], [LIBSYSTEM])
        self.assertIsNone(macho_minos.full_floor_list("14.0", lists))
        full_list(lists, "14.0", ["_kill"], [LIBSYSTEM])
        self.assertEqual(macho_minos.full_floor_list("14.0", lists).name, "exports-14.0.bin")
        self.assertEqual(macho_minos.full_floor_list("14.6", lists).name, "exports-14.4.bin")
        self.assertEqual(self.scan(macho(AUDIT_TOKEN_SIGNAL, library=LIBSYSTEM), exports_dir=lists).returncode, 1)

    def test_a_strong_load_of_a_library_the_floor_lacks_fails(self):
        lists = self.tmpdir()
        full_list(lists, "14.0", ["_kill"], [LIBSYSTEM], absent=[NEW_FRAMEWORK])
        run = self.scan(macho("_OBJC_CLASS_$_NewerThing", library=NEW_FRAMEWORK), exports_dir=lists)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("does not have", run.stdout)
        self.assertEqual(self.scan(macho("_OBJC_CLASS_$_NewerThing", weak_library=True, library=NEW_FRAMEWORK),
                                   exports_dir=lists).returncode, 0)

    def test_a_strong_load_of_a_library_the_list_never_examined_fails(self):
        """Deny by default: a framework the app newly links has no proof it exists on the floor."""
        lists = self.tmpdir()
        full_list(lists, "14.0", ["_kill"], [LIBSYSTEM])
        run = self.scan(macho("_OBJC_CLASS_$_NewerThing", library=NEW_FRAMEWORK), exports_dir=lists)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("never examined", run.stdout)
        # A weak load passes: dyld skips a missing weak library, and ld64 makes every import from it weak (null when
        # missing), as the Swift-only scan also assumed.
        self.assertEqual(self.scan(macho("_OBJC_CLASS_$_NewerThing", weak_library=True, library=NEW_FRAMEWORK),
                                   exports_dir=lists).returncode, 0)

    def test_a_list_of_another_major_never_stands_in(self):
        lists = self.tmpdir()
        full_list(lists, "14.0", ["_kill"], [LIBSYSTEM])
        self.assertIsNone(macho_minos.full_floor_list("15.0", lists))

    def test_a_full_list_without_its_record_is_a_usage_error(self):
        lists = self.tmpdir()
        full_list(lists, "14.0", ["_kill"], [LIBSYSTEM])
        (lists / "exports-14.0.json").unlink()
        self.assertEqual(self.scan(macho("_kill", library=LIBSYSTEM), exports_dir=lists).returncode, 2)

    def test_every_checked_in_list_is_named_for_the_build_routing(self):
        on_disk = {f"macos-floor/{p.name}" for p in FULL_14_0.parent.iterdir() if p.suffix in (".bin", ".json")}
        self.assertEqual(on_disk, set(macho_minos.FLOOR_LISTS))

    def test_parse_dump_reads_the_14_and_27_dyld_info_formats(self):
        dump = "\n".join([
            "### sw_vers", "ProductName:\t\tmacOS", "ProductVersion:\t\t14.0", "BuildVersion:\t\t23A339",
            f"### {LIBSYSTEM}", f"{LIBSYSTEM} [arm64e]:", "    -exports:", "        offset      symbol",
            "        0x49AE9D60  ___crashreporter_info__", "        0x00001AAC  dyld_stub_binder",
            "        0x00002000  _vDSP_vadd [resolver=0x1234]",
            "#### dependents", f"{LIBSYSTEM} [arm64e]:", "    -dependents:", "        attributes     load path",
            "        re-export      /usr/lib/system/libsystem_kernel.dylib",
            "### /usr/lib/system/libsystem_kernel.dylib", "/usr/lib/system/libsystem_kernel.dylib [arm64e]:",
            "    -exports:", "        offset      symbol", "        0x00000010  _kill",
            "#### dependents", "/usr/lib/system/libsystem_kernel.dylib [arm64e]:", "    -linked_dylibs:",
            "        attributes       load path", "        re-export        /usr/lib/system/libother.dylib",
            "### /System/Library/Frameworks/Accelerate.framework/Versions/A/Accelerate",
            "/System/Library/Frameworks/Accelerate.framework/Versions/A/Accelerate [arm64e]:", "    -exports:",
            "        offset      symbol",
            f"### {NEW_FRAMEWORK}", "#### dependents", ""])
        sw, libs, opened = macho_minos.parse_dump(dump)
        self.assertEqual((sw["ProductVersion"], sw["BuildVersion"]), ("14.0", "23A339"))
        self.assertEqual(libs[LIBSYSTEM], ["___crashreporter_info__", "dyld_stub_binder", "_vDSP_vadd"])
        self.assertEqual(libs["/usr/lib/system/libsystem_kernel.dylib"], ["_kill"])
        self.assertNotIn("/usr/lib/system/libother.dylib", libs)
        # An umbrella that exports nothing itself is on the system; a library dyld_info could not open is not.
        self.assertIn("/System/Library/Frameworks/Accelerate.framework/Versions/A/Accelerate", opened)
        self.assertNotIn(NEW_FRAMEWORK, opened)


if __name__ == "__main__":
    unittest.main()
