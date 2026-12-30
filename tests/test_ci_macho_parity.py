#!/usr/bin/env python3
"""The Mach-O parity verdict for the Linux-built (shadow) macOS artifacts.

The macOS cross-compile shadow job builds the same binaries on Linux and
compares each with the Mac-built one. These tests pin which differences fail
the comparison and which are accepted as linker/compiler-vendor noise.
"""
import importlib.util
import io
import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("macho_parity", ROOT / "scripts/ci/macho_parity.py")
parity = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parity)


def info(**overrides):
    base = {
        "bytes": 1000,
        "text_bytes": 600,
        "archs": ["arm64"],
        "build_version": ["platform=macos minos=11.0 sdk=15.5"],
        "load_commands": ["LC_BUILD_VERSION", "LC_CODE_SIGNATURE", "LC_LOAD_DYLIB", "LC_MAIN",
                          "LC_SOURCE_VERSION", "LC_UUID"],
        "dylibs": ["/usr/lib/libSystem.B.dylib", "/usr/lib/libiconv.2.dylib"],
        "undefined": ["___chkstk_darwin", "_malloc", "_write"],
        "exported": ["__mh_execute_header", "_main"],
    }
    base.update(overrides)
    return base


class VerdictTests(unittest.TestCase):
    def verdict(self, mac, linux):
        return parity.evaluate("x", mac, linux)

    def test_identical_artifacts_pass(self):
        self.assertTrue(self.verdict(info(), info())["pass"])

    def test_missing_source_version_and_other_uuid_are_accepted(self):
        linux = info(load_commands=["LC_BUILD_VERSION", "LC_CODE_SIGNATURE", "LC_LOAD_DYLIB", "LC_MAIN", "LC_UUID"])
        self.assertTrue(self.verdict(info(), linux)["pass"])

    def test_stack_probe_import_only_on_mac_is_accepted(self):
        linux = info(undefined=["_malloc", "_write"])
        self.assertTrue(self.verdict(info(), linux)["pass"])

    def test_new_import_on_linux_fails(self):
        linux = info(undefined=["___chkstk_darwin", "_malloc", "_strstr", "_write"])
        result = self.verdict(info(), linux)
        self.assertFalse(result["pass"])
        self.assertFalse(result["checks"]["undefined_symbols"])

    def test_extra_dylib_fails(self):
        linux = info(dylibs=["/usr/lib/libSystem.B.dylib", "/usr/lib/libcharset.1.dylib", "/usr/lib/libiconv.2.dylib"])
        self.assertFalse(self.verdict(info(), linux)["checks"]["dylibs"])

    def test_deployment_target_mismatch_fails_but_sdk_version_does_not(self):
        self.assertFalse(self.verdict(info(), info(build_version=["platform=macos minos=13.0 sdk=15.5"]))["pass"])
        self.assertTrue(self.verdict(info(), info(build_version=["platform=macos minos=11.0 sdk=26.4"]))["pass"])

    def test_old_version_min_command_must_match(self):
        mac = info(build_version=["LC_VERSION_MIN_MACOSX 10.12"],
                   load_commands=["LC_CODE_SIGNATURE", "LC_LOAD_DYLIB", "LC_MAIN", "LC_VERSION_MIN_MACOSX"])
        linux = info(build_version=["platform=macos minos=10.12 sdk=15.5"],
                     load_commands=["LC_BUILD_VERSION", "LC_CODE_SIGNATURE", "LC_LOAD_DYLIB", "LC_MAIN"])
        self.assertFalse(self.verdict(mac, linux)["pass"])

    def test_arm64_executable_without_signature_fails(self):
        linux = info(load_commands=["LC_BUILD_VERSION", "LC_LOAD_DYLIB", "LC_MAIN", "LC_UUID"])
        self.assertFalse(self.verdict(info(), linux)["checks"]["code_signature_if_arm64_exe"])

    def test_rust_symbol_hash_is_ignored(self):
        self.assertEqual(parity.normalize_symbol("__ZN4core3fmt5write17h0123456789abcdefE"),
                         "__ZN4core3fmt5writeE")
        self.assertEqual(parity.normalize_symbol("_ghostty_terminal_new"), "_ghostty_terminal_new")

    def test_executable_rust_symbols_are_not_its_interface(self):
        # Which of two identical Rust functions keeps its global name is a
        # linker choice; an executable's interface is its C-named exports.
        mac = info(exported=["__mh_execute_header", "_main", "__ZN4core7convert4From4fromE_i32"])
        linux = info(exported=["__mh_execute_header", "_main", "__ZN4core7convert4From4fromE_u32",
                               "__RNvXs0_NtCsabc_3std7processNtB5_10ExitStatus3fmt"])
        self.assertTrue(self.verdict(mac, linux)["checks"]["exported_symbols"])
        linux_c = info(exported=["__mh_execute_header", "_main", "_cmux_extra_entry"])
        self.assertFalse(self.verdict(mac, linux_c)["checks"]["exported_symbols"])

    def test_static_archive_rust_exports_still_must_match(self):
        archive = ["LC_BUILD_VERSION", "LC_SYMTAB"]
        mac = info(load_commands=archive, exported=["__ZN3foo3barE", "_cmux_rd_new"])
        linux = info(load_commands=archive, exported=["_cmux_rd_new", "__ZN3foo3bazE"])
        self.assertFalse(self.verdict(mac, linux)["checks"]["exported_symbols"])

    def test_private_externs_are_not_exports(self):
        # Apple's ld -r leaves zstd's private-extern common; cctools ld64 makes it non-external.
        nm = """
aarch64-apple-darwin.o:
0000000000000004 (common) (alignment 2^2) private external _g_ZSTD_threading_useless_symbol
000000000005ca14 (__TEXT,__text) external _cmux_rd_new
0000000000000010 (__TEXT,__text) external __ZN3foo3bar17h0123456789abcdefE
"""
        self.assertEqual(parity.exported_names(nm), ["__ZN3foo3barE", "_cmux_rd_new"])

    def test_relocatable_optimization_hints_are_linker_noise(self):
        archive = ["LC_BUILD_VERSION", "LC_SYMTAB"]
        mac = info(load_commands=archive)
        linux = info(load_commands=archive + ["LC_LINKER_OPTIMIZATION_HINT"])
        self.assertTrue(self.verdict(mac, linux)["checks"]["load_commands_unexpected"])

    def test_inspect_runs_llvm_tools_concurrently(self):
        barrier = threading.Barrier(5, timeout=5.0)

        def fake_run(tool, *args):
            barrier.wait()
            if tool == "llvm-objdump" and "--private-headers" in args:
                return (
                    "Mach header\n"
                    "  MH_MAGIC_64 ARM64 0 0 0 0 0\n"
                    "Load command 0\n"
                    "  cmd LC_BUILD_VERSION\n"
                    "  platform macos\n"
                    "  minos 14.0\n"
                    "  sdk 15.5\n"
                )
            if tool == "llvm-objdump" and "--dylibs-used" in args:
                return "bin:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n"
            if tool == "llvm-size":
                return "Section __text: 420\n"
            if tool == "llvm-nm" and "-u" in args:
                return "_malloc\n"
            if tool == "llvm-nm" and "--defined-only" in args:
                return "0000000000000000 (__TEXT,__text) external _main\n"
            raise AssertionError((tool, args))

        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "bin"
            sample.write_bytes(b"\xcf\xfa\xed\xfe" + b"\0" * 28)
            with mock.patch.object(parity, "_run", side_effect=fake_run):
                got = parity.inspect(str(sample))
        self.assertEqual(got["archs"], ["arm64"])
        self.assertEqual(got["text_bytes"], 420)
        self.assertEqual(got["dylibs"], ["/usr/lib/libSystem.B.dylib"])
        self.assertEqual(got["undefined"], ["_malloc"])
        self.assertEqual(got["exported"], ["_main"])

    def test_main_inspects_mac_and_linux_binaries_concurrently(self):
        barrier = threading.Barrier(2, timeout=5.0)

        def fake_inspect(path):
            barrier.wait()
            return info()

        buf = io.StringIO()
        with mock.patch.object(parity, "inspect", side_effect=fake_inspect), \
                mock.patch("sys.stdout", buf):
            rc = parity.main(["macho_parity.py", "demo", "/tmp/mac", "/tmp/linux"])
        self.assertEqual(rc, 0)
        self.assertTrue(json.loads(buf.getvalue())["pass"])


if __name__ == "__main__":
    unittest.main()
