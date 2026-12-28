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
sys.path.insert(0, str(SCRIPT.parent))
import macho_minos  # noqa: E402
import multiprocessing
import os
import threading
import time

LOGGER_IS_ENABLED = "_$s2os6LoggerV9isEnabled4typeSbSo0a5_log_E2_ta_tF"
LOGGER_INIT = "_$s2os6LoggerV9subsystem8categoryACSS_SStcfC"
LIBSWIFTOS = "/usr/lib/swift/libswiftos.dylib"
# MutableCollection.moveSubranges(_:to:) with RangeSet: libswiftCore exports it from macOS 15 (Swift 6), not on 14.
MOVE_SUBRANGES = "_$sSMsE13moveSubranges_2toSny5IndexQzGs8RangeSetVyADG_ADtF"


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
                              capture_output=True, text=True, stdin=subprocess.DEVNULL)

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
                              "--exports-dir", str(tmp)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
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
        self.assertIn("swift-exports-14.bin", run.stdout)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_MACHO_MINOS_FLOOR_SYMBOLS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
