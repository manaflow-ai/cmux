#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for package_notices.py (stdlib unittest; no network, cargo or zig)."""

from __future__ import annotations

import copy
import json
import struct
from pathlib import Path
import sys
import unittest

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import package_notices as pn  # noqa: E402

CRATES = "<!-- notices-section: rust -->\n## Rust crates\n\n- **lib 1.0.0**: MIT.\n"


class ComposeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.inputs = pn.load_inputs()

    def test_linux_musl_notice_has_every_statically_linked_part(self) -> None:
        text = pn.compose("cmux-tui", "x86_64-unknown-linux-musl", CRATES, self.inputs)
        self.assertIn("musl libc 1.2.5", text)
        self.assertIn((pn.NOTICES / "texts/musl-1.2.5/COPYRIGHT").read_text(), text)
        self.assertIn("rustc 1.100.0", text)
        self.assertIn("COPYRIGHT-library.html", text)
        self.assertIn(f"Zig {self.inputs.toolchains.zig_for('ghostty-next').version}", text)
        self.assertIn("Copyright (c) Zig contributors", text)
        for name in ("highway", "wuffs", "uucode", "simdutf"):
            self.assertIn(name, text)
        self.assertIn("Mitchell Hashimoto", text)
        self.assertIn("- **lib 1.0.0**: MIT.", text)
        self.assertIn("bin/cmux-tui-hook", text)

    def test_darwin_notice_has_no_musl(self) -> None:
        # The real Darwin packages link no musl-derived code (package-notices.json
        # darwin.review); check-darwin-binary keeps that true for each package build.
        text = pn.compose("cmux-tui", "aarch64-apple-darwin", CRATES, self.inputs)
        self.assertNotIn("## musl libc 1.2.5", text)
        self.assertNotIn("musl as a whole is licensed", text)
        self.assertIn("rustc 1.100.0", text)

    def test_every_target_credits_the_embedded_shell_integration(self) -> None:
        # cmux-tui embeds ghostty-next shell integration with include_str! on every
        # target, bash-preexec 0.7.0 (MIT) among it.
        for kind in ("cmux-tui", "relay"):
            for target in pn.TARGETS:
                with self.subTest(kind=kind, target=target):
                    text = pn.compose(kind, target, CRATES, self.inputs)
                    self.assertIn("bash/bash-preexec.sh", text)
                    self.assertIn("Copyright (c) 2017 Ryan Caloras and contributors", text)
                    self.assertIn("based on Kitty", text)

    def test_unix_notices_cover_the_agent_screen_detection_plugin(self) -> None:
        # npm and wheel packages for macOS and Linux ship bin/cmux-agent-screen-detection
        # (GPL-3.0-or-later AND Apache-2.0); the herdr Apache-2.0 text must ship with it.
        apache = pn.SCREEN_DETECTION_APACHE.read_text(encoding="utf-8")
        for target in ("aarch64-apple-darwin", "x86_64-apple-darwin", "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"):
            with self.subTest(target=target):
                text = pn.compose("cmux-tui", target, CRATES, self.inputs)
                self.assertIn("bin/cmux-agent-screen-detection", text.splitlines()[0])
                self.assertIn("herdr agent-detection material", text)
                self.assertIn(apache.rstrip("\n"), text)
        for kind, target in (("cmux-tui", "x86_64-pc-windows-gnu"), ("relay", "aarch64-unknown-linux-musl")):
            with self.subTest(kind=kind, target=target):
                text = pn.compose(kind, target, CRATES, self.inputs)
                self.assertNotIn("cmux-agent-screen-detection", text)

    def test_linux_notices_name_the_terminal_host(self) -> None:
        # npm and wheel packages for Linux ship bin/cmux-tui-host beside bin/cmux-tui (CMUX-571).
        for target in ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"):
            with self.subTest(target=target):
                text = pn.compose("cmux-tui", target, CRATES, self.inputs)
                self.assertIn("bin/cmux-tui-host", text.splitlines()[0])
        for kind, target in (("cmux-tui", "aarch64-apple-darwin"), ("relay", "aarch64-unknown-linux-musl")):
            with self.subTest(kind=kind, target=target):
                text = pn.compose(kind, target, CRATES, self.inputs)
                self.assertNotIn("bin/cmux-tui-host", text.splitlines()[0])

    def test_relay_notice_names_its_binaries(self) -> None:
        text = pn.compose("relay", "aarch64-unknown-linux-musl", CRATES, self.inputs)
        self.assertIn("bin/chatmux-relay", text)
        self.assertIn("musl libc 1.2.5", text)

    def test_compose_is_deterministic(self) -> None:
        a = pn.compose("cmux-tui", "x86_64-unknown-linux-musl", CRATES, self.inputs)
        b = pn.compose("cmux-tui", "x86_64-unknown-linux-musl", CRATES, pn.load_inputs())
        self.assertEqual(a, b)

    def test_windows_notice_has_the_reviewed_mingw_w64_and_gcc_runtime_texts(self) -> None:
        # The 2026-10-05 independent review of the real x86_64-pc-windows-gnu
        # link (package-notices.json windows_gnu.review): mingw-w64 13.0.0 CRT,
        # GCC 15.2.0 libgcc_eh/crtbegin, Zig compiler_rt (musl-derived math).
        text = pn.compose("cmux-tui", "x86_64-pc-windows-gnu", CRATES, self.inputs)
        self.assertIn("MinGW-w64 runtime licensing", text)
        self.assertIn("Copyright (c) 2009, 2010, 2011, 2012, 2013 by the mingw-w64 project", text)
        self.assertIn("This file has no copyright assigned and is placed in the Public Domain.", text)
        self.assertIn("GCC RUNTIME LIBRARY EXCEPTION", text)
        self.assertIn("Version 3.1, 31 March 2009", text)
        self.assertIn("musl as a whole is licensed under the following standard MIT license", text)
        self.assertIn("rustc 1.100.0", text)
        self.assertIn(f"Zig {self.inputs.toolchains.zig_for('ghostty-next').version}", text)
        for name in ("highway", "wuffs", "uucode", "simdutf"):
            self.assertIn(name, text)
        self.assertNotIn("musl libc 1.2.5", text)  # no musl libc on Windows, only musl-derived math
        self.assertIn("bin/cmux-tui-hook", text)

    def test_windows_relay_notice_names_its_binaries(self) -> None:
        text = pn.compose("relay", "x86_64-pc-windows-gnu", CRATES, self.inputs)
        self.assertIn("bin/chatmux-relay", text)
        self.assertIn("MinGW-w64 runtime licensing", text)

    def test_windows_is_a_generated_target(self) -> None:
        self.assertIn("x86_64-pc-windows-gnu", pn.TARGETS)

    def test_an_unknown_target_is_refused(self) -> None:
        with self.assertRaises(pn.NoticeError):
            pn.compose("cmux-tui", "riscv64gc-unknown-linux-gnu", CRATES, self.inputs)


class WindowsToolchainTest(unittest.TestCase):
    """The review covers one toolchain: the build job's linker and every GCC
    ident in a packaged binary must be that toolchain."""

    REVIEWED_GCC = "x86_64-w64-mingw32-gcc.exe (x86_64-posix-seh-rev1, Built by MinGW-Builds project) 15.2.0\nCopyright (C) 2025 Free Software Foundation, Inc.\n"
    REVIEWED_MACROS = "#define __MINGW64_VERSION_MAJOR 13\n#define __MINGW64_VERSION_MINOR 0\n#define __MINGW64_VERSION_BUGFIX 0\n#define _UCRT 1\n"

    def setUp(self) -> None:
        self.inputs = pn.load_inputs()

    def test_the_reviewed_toolchain_passes(self) -> None:
        self.assertEqual(pn.windows_toolchain_problems(self.REVIEWED_GCC, self.REVIEWED_MACROS, self.inputs), [])

    def test_another_gcc_build_fails(self) -> None:
        gcc = "x86_64-w64-mingw32-gcc.exe (Rev8, Built by MSYS2 project) 15.2.0\n"
        [problem] = pn.windows_toolchain_problems(gcc, self.REVIEWED_MACROS, self.inputs)
        self.assertIn("MSYS2", problem)

    def test_another_mingw_w64_runtime_fails(self) -> None:
        macros = self.REVIEWED_MACROS.replace("MAJOR 13", "MAJOR 14")
        [problem] = pn.windows_toolchain_problems(self.REVIEWED_GCC, macros, self.inputs)
        self.assertIn("14.0.0", problem)

    def test_an_msvcrt_runtime_fails(self) -> None:
        macros = self.REVIEWED_MACROS.replace("#define _UCRT 1\n", "")
        [problem] = pn.windows_toolchain_problems(self.REVIEWED_GCC, macros, self.inputs)
        self.assertIn("UCRT", problem)

    def test_binary_idents_must_be_the_reviewed_gcc(self) -> None:
        reviewed = b"GCC: (x86_64-posix-seh-rev1, Built by MinGW-Builds project) 15.2.0\x00"
        self.assertEqual(pn.windows_binary_problems(b"MZ" + reviewed * 3, self.inputs), [])
        self.assertEqual(pn.windows_binary_problems(b"MZ no C objects", self.inputs), [])
        [problem] = pn.windows_binary_problems(reviewed + b"GCC: (Rev8, Built by MSYS2 project) 15.2.0\x00", self.inputs)
        self.assertIn("MSYS2", problem)

    def test_the_cross_build_archive_is_the_reviewed_one(self) -> None:
        url, sha = pn.windows_toolchain_archive(self.inputs)
        self.assertTrue(url.endswith("x86_64-15.2.0-release-posix-seh-ucrt-rt_v13-rev1.7z"), url)
        self.assertEqual(sha, "029bd02b5bce7c10fd9476165b3fe178239fe1838ad62516b5c3e0921bb283cf")

    def _sysroot(self, root: Path, gcc: str = "15.2.0") -> Path:
        (root / "lib/gcc/x86_64-w64-mingw32" / gcc).mkdir(parents=True)
        for name in ("libgcc.a", "libgcc_eh.a"):
            (root / "lib/gcc/x86_64-w64-mingw32" / gcc / name).write_bytes(b"!<arch>\n")
        (root / "x86_64-w64-mingw32/lib").mkdir(parents=True)
        for name in ("crt2.o", "libmingw32.a", "libmingwex.a", "libucrt.a"):
            (root / "x86_64-w64-mingw32/lib" / name).write_bytes(b"x")
        return root

    def test_the_reviewed_sysroot_passes(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = self._sysroot(Path(tmp))
            self.assertEqual(pn.windows_sysroot_problems(root, self.REVIEWED_MACROS, self.inputs), [])

    def test_a_sysroot_of_another_gcc_or_mingw_fails(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = self._sysroot(Path(tmp), gcc="14.2.0")
            problems = pn.windows_sysroot_problems(root, self.REVIEWED_MACROS.replace("MAJOR 13", "MAJOR 12"), self.inputs)
            self.assertTrue(any("12.0.0" in p for p in problems), problems)
            self.assertTrue(any("libgcc.a is missing" in p for p in problems), problems)
        with tempfile.TemporaryDirectory() as tmp:
            root = self._sysroot(Path(tmp))
            [problem] = pn.windows_sysroot_problems(root, self.REVIEWED_MACROS.replace("#define _UCRT 1\n", ""), self.inputs)
            self.assertIn("UCRT", problem)


class DataTest(unittest.TestCase):
    def test_shipped_data_is_consistent(self) -> None:
        self.assertEqual(pn.data_problems(pn.load_inputs()), [])

    def test_a_stored_text_must_match_its_sha256(self) -> None:
        inputs = pn.load_inputs()
        inputs.data = copy.deepcopy(inputs.data)
        inputs.data["musl"]["sha256"] = "0" * 64
        [problem] = pn.data_problems(inputs)
        self.assertIn("musl-1.2.5/COPYRIGHT", problem)

    def test_a_linked_package_without_texts_fails(self) -> None:
        inputs = pn.load_inputs()
        inputs.data = copy.deepcopy(inputs.data)
        del inputs.data["libghostty_vt"]["owners"]["N-V-__8AAP5JWgCGP_AD0teWpa4krRvE9VPZzvviGdbmN4jI"]
        problems = pn.data_problems(inputs)
        self.assertTrue(any("wuffs" in p or "N-V-__8AAP5JWgCGP" in p for p in problems), problems)

    def test_a_windows_runtime_text_must_match_its_sha256(self) -> None:
        inputs = pn.load_inputs()
        inputs.data = copy.deepcopy(inputs.data)
        inputs.data["windows_gnu"]["files"][0]["sha256"] = "0" * 64
        [problem] = pn.data_problems(inputs)
        self.assertIn(inputs.data["windows_gnu"]["files"][0]["file"], problem)

    def test_texts_for_another_ghostty_next_commit_fail(self) -> None:
        inputs = pn.load_inputs()
        inputs.graph = json.loads(json.dumps(inputs.graph))
        inputs.graph["commit"] = "c" * 40
        problems = pn.data_problems(inputs)
        self.assertTrue(any("c" * 40 in p for p in problems), problems)


def macho(symbols: list[tuple[str, bool]], *, fat: bool = False) -> bytes:
    """A minimal 64-bit Mach-O with LC_SYMTAB: (name, defined in a section)."""
    strings, entries = b"\0", b""
    for name, defined in symbols:
        entries += struct.pack("<IBBHQ", len(strings), 0x0E if defined else 0x01, 1 if defined else 0, 0, 0x1000)
        strings += name.encode() + b"\0"
    header_size, command_size = 32, 24
    symoff = header_size + command_size
    stroff = symoff + len(entries)
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, command_size, 0, 0)
    command = struct.pack("<IIIIII", 2, command_size, symoff, len(symbols), stroff, len(strings))
    thin = header + command + entries + strings
    if not fat:
        return thin
    return struct.pack(">II", 0xCAFEBABE, 1) + struct.pack(">iiIII", 0x0100000C, 0, 4096, len(thin), 12) + b"\0" * (4096 - 28) + thin


class DarwinBinaryTest(unittest.TestCase):
    """The Darwin packages carry no musl text because their real link has no
    musl-derived Zig code (darwin.review): check-darwin-binary keeps it so."""

    def setUp(self) -> None:
        self.inputs = pn.load_inputs()

    def problems(self, symbols: list[tuple[str, bool]], **kwargs) -> list[str]:
        return pn.darwin_binary_problems(macho(symbols, **kwargs), self.inputs)

    def test_the_review_records_the_real_package_evidence(self) -> None:
        darwin = self.inputs.data["darwin"]
        self.assertEqual(darwin["zig"], self.inputs.toolchains.zig_for("ghostty-next").version)
        self.assertIn("41861545663", darwin["review"]["artifact"])
        self.assertEqual(sorted(darwin["compiler_rt_modules"]), ["float_from_int", "powiXf2", "ssp", "udivmod"])

    def test_a_binary_without_zig_code_passes(self) -> None:
        self.assertEqual(self.problems([("_main", True), ("_pow", False)]), [])

    def test_the_reviewed_compiler_rt_modules_pass(self) -> None:
        symbols = [("_main", True), ("_compiler_rt.udivmod.__udivti3", True), ("_compiler_rt.ssp.__chk_fail", True), ("_terminal.color.RGB.parse", True)]
        self.assertEqual(self.problems(symbols), [])
        self.assertEqual(self.problems(symbols, fat=True), [])

    def test_an_unreviewed_compiler_rt_module_fails(self) -> None:
        [problem] = self.problems([("_main", True), ("_compiler_rt.floor_ceil.ceil", True)])
        self.assertIn("compiler_rt.floor_ceil", problem)

    def test_the_libghostty_vt_palette_generator_fails(self) -> None:
        # ghostty_color_palette_generate -> LAB.fromRgb inlines std.math.cbrt (ported from musl).
        [problem] = self.problems([("_main", True), ("_terminal.color.RGB.parse", True), ("_ghostty_color_palette_generate", True)])
        self.assertIn("ghostty_color_palette_generate", problem)

    def test_a_musl_ported_zig_function_fails(self) -> None:
        for name in ("_math.cbrt.cbrt32", "_math.atan2.atan2_32", "_math.complex.exp.exp", "_Io.Threaded.writeResolutionQuery"):
            with self.subTest(name=name):
                self.assertEqual(len(self.problems([("_main", True), (name, True)])), 1)

    def test_a_binary_without_symbols_fails_closed(self) -> None:
        [problem] = self.problems([])
        self.assertIn("symbol table", problem)

    def test_libghostty_vt_without_local_zig_symbols_fails_closed(self) -> None:
        # A binary stripped of local symbols keeps its exports but hides inlined Zig code.
        [problem] = self.problems([("_main", True), ("_ghostty_terminal_new", True)])
        self.assertIn("local symbols", problem)

    def test_a_non_macho_file_fails(self) -> None:
        self.assertTrue(pn.darwin_binary_problems(b"#!/bin/sh\n", self.inputs))

    def test_a_new_zig_needs_a_new_review(self) -> None:
        inputs = pn.load_inputs()
        shipped = inputs.toolchains.zig_for("ghostty-next").version
        # Another reviewed Zig (one CI may install, whose LICENSE is bundled) is not
        # the Zig libghostty-vt builds with, so its Darwin review does not count.
        others = [z.version for z in inputs.toolchains.zig if z.version != shipped]
        for version in [*others, "0.15.2"]:
            with self.subTest(version=version):
                inputs.data = copy.deepcopy(inputs.data)
                inputs.data["darwin"]["zig"] = version
                problems = pn.data_problems(inputs)
                self.assertTrue(any("darwin" in p and shipped in p for p in problems), problems)


class PublishProvenanceTest(unittest.TestCase):
    """Coverage restored from 2345a8c6e78 (dropped with the Windows pending notice)."""

    def test_publish_workflows_take_packages_only_from_release_runs(self) -> None:
        # The release run's notices come from package_notices.py generate.
        workflows = HERE.parents[2] / ".github/workflows"
        for name in ("tui-publish-npm.yml", "tui-publish-pypi.yml"):
            text = (workflows / name).read_text()
            self.assertIn('artifact_path=".github/workflows/cmux-tui-release.yml"', text, name)

    def test_a_package_without_a_generated_notice_fails_the_contract(self) -> None:
        import tempfile

        import package_contract  # noqa: PLC0415

        with tempfile.TemporaryDirectory() as tmp:
            problem = package_contract._notice_problem(b"some notice\n", Path(tmp), "cmux-tui", "x86_64-pc-windows-gnu", "cmux-tui-win32-x64")
        self.assertIsNotNone(problem)
        self.assertIn("no generated notice", problem)


if __name__ == "__main__":
    unittest.main()
