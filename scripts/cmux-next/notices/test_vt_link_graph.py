#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for vt_link_graph.py: attribution of DWARF source paths, and where Zig's packages come from (no zig)."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import vt_link_graph as graph  # noqa: E402

SRC, CACHE, LIB = "/w/src", "/w/cache", "/zig/lib"
UUCODE = "uucode-0.2.0-ZZjBPuuFVgC8YZ8eld4fOKsZANLIhTFMzULQxhkLi1C7"
HWY = "N-V-__8AAGmZhABbsPJLfbqrh6JTHsXhY6qCaLAQyx25e0XE"


class AttributeTest(unittest.TestCase):
    def test_paths_are_sorted_into_their_owners(self) -> None:
        result = graph.attribute([
            f"{SRC}/zig-pkg/{UUCODE}/src/x.zig",
            f"{CACHE}/p/{HWY}/hwy/a.cc",
            f"{CACHE}/p/{HWY}/hwy/b.h",
            f"{SRC}/src/terminal/Parser.zig",
            f"{SRC}/pkg/highway/bridge.cpp",
            f"{SRC}/vendor/glad/src/gl.c",
            f"{SRC}/.zig-cache/o/abc/options.zig",
            f"{CACHE}/b/0b1ecd183bf230efed890ea5f252abf9/builtin.zig",
            f"{LIB}/std/math.zig",
            f"{LIB}/compiler_rt/udivmod.zig",
            f"{LIB}/libc/include/any-macos-any/stdio.h",
            "/usr/include/elsewhere.h",
            "",
        ], SRC, CACHE, LIB)
        self.assertEqual(result["packages"], sorted([HWY, UUCODE]))
        self.assertEqual(result["package_files"], {HWY: 2, UUCODE: 1})
        self.assertEqual(result["vendored"], {"pkg/highway": 1, "vendor/glad": 1})
        self.assertEqual(result["ghostty_files"], 1)
        self.assertEqual(result["generated_files"], 2)
        self.assertEqual(result["zig_lib"], {"compiler_rt": 1, "libc": 1, "std": 1})
        self.assertEqual(result["unattributed"], ["/usr/include/elsewhere.h"])

    def test_a_windows_relative_generated_path_is_generated(self) -> None:
        # Zig 0.17.0's CodeView records generated files relative to the build
        # root with backslashes; they are generated files, not unattributed.
        result = graph.attribute([
            ".zig-cache\\o\\d87431268936e492a56af94267838893\\generated.zig",
            "src\\terminal\\Parser.zig",
        ], SRC, CACHE, LIB)
        self.assertEqual(result["unattributed"], [])
        self.assertEqual(result["generated_files"], 1)
        self.assertEqual(result["ghostty_files"], 1)

    def test_zig_env_is_read_as_json_or_zon(self) -> None:
        self.assertEqual(graph.zig_env_fields('{"lib_dir": "/a", "version": "0.15.2"}')["lib_dir"], "/a")
        self.assertEqual(graph.zig_env_fields('.{\n    .lib_dir = "/b",\n    .version = "0.16.0",\n}\n')["lib_dir"], "/b")

    def test_codeview_file_checksum_names_are_read(self) -> None:
        # llvm-readobj --codeview output of zig's x86_64-windows-gnu archive.
        lines = [
            "      Filename: /w/src/zig-pkg/N-V-wuffs/release/c/wuffs-v0.4.c (0x0)",
            "    FilenameSegment [",
            "      Filename: /usr/local/lib/zig/lib/std/log.zig (0x120)",
        ]
        names = [m.group(1) for m in map(graph.CODEVIEW_FILE.match, lines) if m]
        self.assertEqual(names, ["/w/src/zig-pkg/N-V-wuffs/release/c/wuffs-v0.4.c", "/usr/local/lib/zig/lib/std/log.zig"])
        self.assertIn("x86_64-windows-gnu", graph.DEFAULT_TARGETS)


class PackageSourceTest(unittest.TestCase):
    """generate() with a stand-in zig: every target's build finds the mirror's packages in its cache."""

    LOCK = f"# comment\nmirror https://example.invalid/\n{HWY} {'0' * 64} ghostty,vt https://a.invalid/x.tar.gz -\n" \
        f"{UUCODE} {'0' * 64} ghostty https://a.invalid/y.tar.gz -\n"

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        (self.tmp / "lock").write_text(self.LOCK, encoding="utf-8")

    def seed(self, body: str) -> Path:
        script = self.tmp / "seed.sh"
        script.write_text(body, encoding="utf-8")
        return script

    def test_the_mirror_seed_writes_the_vt_packages(self) -> None:
        cache = self.tmp / "cache"
        seed = self.seed(f'[ "$CMUX_ZIG_LOCK_TAG" = vt ] && mkdir -p "$1/p" && : > "$1/p/{HWY}.tar.gz"\n')
        with mock.patch.dict(os.environ, {"CI": "true", "CMUX_ZIG_MIRROR_ONLY": ""}):
            graph.seed_packages(cache, self.tmp, seed, self.tmp / "lock")
        self.assertTrue((cache / "p" / f"{HWY}.tar.gz").is_file())

    def test_a_package_the_mirror_lacks_is_named_in_ci(self) -> None:
        seed = self.seed('mkdir -p "$1/p"\n')
        with mock.patch.dict(os.environ, {"CI": "true", "CMUX_ZIG_MIRROR_ONLY": ""}):
            with self.assertRaises(SystemExit) as failed:
                graph.seed_packages(self.tmp / "cache", self.tmp, seed, self.tmp / "lock")
        self.assertIn(HWY, str(failed.exception))
        self.assertNotIn(UUCODE, str(failed.exception))
        with mock.patch.dict(os.environ, {"CI": "", "CMUX_ZIG_MIRROR_ONLY": "0"}):
            graph.seed_packages(self.tmp / "cache", self.tmp, seed, self.tmp / "lock")

    def test_every_targets_build_starts_with_the_seeded_packages(self) -> None:
        builds = []

        def run(*args: str, cwd=None, env=None) -> str:
            if args[:2] == ("zig", "env"):
                return '{"lib_dir": "/zig/lib", "version": "0.17.0"}'
            if args[:2] == ("zig", "build"):
                cache = Path(env["ZIG_GLOBAL_CACHE_DIR"])
                builds.append(((cache / "p" / f"{HWY}.tar.gz").is_file(), env.get("https_proxy"), "NO_PROXY" in env))
                out = Path(args[args.index("--prefix") + 1]) / "lib"
                out.mkdir(parents=True)
                (out / "libghostty-vt.a").touch()
            elif args[0] == "git" and "worktree" in args:
                Path(args[-2]).mkdir(parents=True)
                (Path(args[-2]) / "build.zig.zon").write_text('.version = "1.2.3",\n', encoding="utf-8")
            elif args[0] == "git" and "show" in args:
                return '.arg("-Demit-lib-vt=true")'
            return ""

        def seed(cache: Path, src: Path) -> None:
            (cache / "p").mkdir(parents=True)
            (cache / "p" / f"{HWY}.tar.gz").touch()

        args = argparse.Namespace(repo=self.tmp, target=["aarch64-macos", "x86_64-linux-musl"], dwarfdump="dd", readobj="ro", keep=False)
        with mock.patch.dict(os.environ, {"CI": "true", "CMUX_ZIG_MIRROR_ONLY": "", "NO_PROXY": "*"}), \
                mock.patch.object(graph, "run", run), mock.patch.object(graph, "seed_packages", seed, create=True), \
                mock.patch.object(graph, "source_paths", lambda *a: ["src/a.zig"]), \
                mock.patch.object(graph.vt, "resolve_vt_source", lambda *a: ("ghostty-next", "c" * 40)), \
                mock.patch.object(graph.vt, "declared_packages", lambda *a: []):
            graph.generate(args)
        self.assertEqual(builds, [(True, "http://127.0.0.1:9", False)] * 2)

    def test_the_real_lock_has_vt_packages(self) -> None:
        root = Path(subprocess.run(["git", "-C", str(HERE), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip())
        self.assertTrue(graph.SEED.is_file())
        hashes = graph.lock_hashes((root / "scripts/ci/zig-packages.lock").read_text(encoding="utf-8"), graph.LOCK_TAG)
        self.assertTrue(any(h.startswith("aro-") for h in hashes))


if __name__ == "__main__":
    unittest.main()
