#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for toolchain_notices.py and toolchains.json (stdlib unittest, no
network, no cargo, no zig)."""

from __future__ import annotations

import gzip
import hashlib
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(HERE))
import toolchain_notices as tn  # noqa: E402

COMMIT_A = "a" * 40
COMMIT_B = "b" * 40


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class Fixture:
    """A repo with two rust-toolchain.toml files, two Ghostty manifests and a manifest."""

    def __init__(self, root: Path):
        self.root = root
        self.texts = root / "texts"
        self.files = {
            "rust-1.95.0/COPYRIGHT-library.html": b"<html>rust 1.95.0 library</html>\n",
            "rust-1.88.0/COPYRIGHT-library.html": b"<html>rust 1.88.0 library</html>\n",
            "zig-0.16.0/LICENSE": b"The MIT License (Expat)\n\nCopyright (c) Zig contributors\n",
        }
        for rel, data in self.files.items():
            (self.texts / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.texts / rel).write_bytes(data)
        self.write("cmux-tui/rust-toolchain.toml", '[toolchain]\nchannel = "1.95.0"\nprofile = "minimal"\n')
        self.write("Native/DiffSidecar/rust-toolchain.toml", '[toolchain]\nchannel = "1.88.0"\n')
        self.write("ghostty-next/build.zig.zon", '.{\n    .minimum_zig_version = "0.16.0",\n}\n')
        self.manifest = {
            "bundle_dir": "Contents/Resources/toolchain-licenses",
            "rust": [
                {"version": "1.95.0", "rustc_commit": COMMIT_A, "file": "rust-1.95.0/COPYRIGHT-library.html",
                 "sha256": sha(self.files["rust-1.95.0/COPYRIGHT-library.html"]), "source": "fixture",
                 "toolchain_files": ["cmux-tui/rust-toolchain.toml"], "binaries": "bin/cmux"},
                {"version": "1.88.0", "rustc_commit": COMMIT_B, "file": "rust-1.88.0/COPYRIGHT-library.html",
                 "sha256": sha(self.files["rust-1.88.0/COPYRIGHT-library.html"]), "source": "fixture",
                 "toolchain_files": ["Native/DiffSidecar/rust-toolchain.toml"], "binaries": "bin/cmux-diff-sidecar"},
            ],
            "zig": [
                {"version": "0.16.0", "ci_version": "0.16.0", "file": "zig-0.16.0/LICENSE", "sha256": sha(self.files["zig-0.16.0/LICENSE"]),
                 "source": "fixture", "ghostty_sources": ["ghostty-next"], "binaries": "bin/cmux"},
            ],
        }

    def write(self, rel: str, text: str) -> None:
        (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.root / rel).write_text(text)

    def load(self) -> "tn.Manifest":
        return tn.Manifest.from_dict(self.manifest, self.texts)

    def add_zig(self, version: str, sources: list) -> None:
        rel = f"zig-{version}/LICENSE"
        self.files[rel] = self.files["zig-0.16.0/LICENSE"]
        (self.texts / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.texts / rel).write_bytes(self.files[rel])
        self.manifest["zig"].append(
            {"version": version, "ci_version": version, "file": rel, "sha256": sha(self.files[rel]),
             "source": "fixture", "ghostty_sources": sources, "binaries": "bin/cmux"})


class ToolchainNoticesTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.fx = Fixture(Path(self._tmp.name))

    def tearDown(self) -> None:
        self._tmp.cleanup()

    # Repository ties -----------------------------------------------------------

    def test_a_consistent_repo_has_no_problems(self) -> None:
        self.assertEqual(tn.repo_problems(self.fx.load(), self.fx.root), [])

    def test_a_rust_toolchain_bump_stops_until_reviewed(self) -> None:
        self.fx.write("cmux-tui/rust-toolchain.toml", '[toolchain]\nchannel = "1.96.0"\n')
        [problem] = tn.repo_problems(self.fx.load(), self.fx.root)
        self.assertIn("cmux-tui/rust-toolchain.toml", problem)
        self.assertIn("1.96.0", problem)
        self.assertIn("COPYRIGHT-library.html", problem)

    def test_a_zig_bump_in_ghostty_next_stops_until_reviewed(self) -> None:
        self.fx.write("ghostty-next/build.zig.zon", '.{\n    .minimum_zig_version = "0.17.0",\n}\n')
        [problem] = tn.repo_problems(self.fx.load(), self.fx.root)
        self.assertIn("ghostty-next/build.zig.zon", problem)
        self.assertIn("0.17.0", problem)

    def test_the_exact_ci_zig_version_must_be_recorded_and_match(self) -> None:
        self.fx.manifest["zig"][0]["ci_version"] = "0.16.1"
        [problem] = tn.repo_problems(self.fx.load(), self.fx.root)
        self.assertIn("ci_version", problem)
        self.assertIn("0.16.1", problem)
        del self.fx.manifest["zig"][0]["ci_version"]
        with self.assertRaises(tn.ManifestError):
            self.fx.load()

    def test_a_missing_ghostty_manifest_fails_instead_of_passing(self) -> None:
        (self.fx.root / "ghostty-next/build.zig.zon").unlink()
        [problem] = tn.repo_problems(self.fx.load(), self.fx.root)
        self.assertIn("ghostty-next/build.zig.zon", problem)
        self.assertIn("git submodule update --init ghostty-next", problem)

    def test_the_classic_ghostty_submodule_is_not_read(self) -> None:
        # The Zig minimum comes from ghostty-next only: a checkout without the classic
        # `ghostty` submodule passes, and a different Zig in classic Ghostty is ignored.
        self.assertFalse((self.fx.root / "ghostty").exists())
        self.assertEqual(tn.repo_problems(self.fx.load(), self.fx.root), [])
        self.fx.write("ghostty/build.zig.zon", '.{\n    .minimum_zig_version = "0.15.2",\n}\n')
        self.assertEqual(tn.repo_problems(self.fx.load(), self.fx.root), [])

    def test_a_second_reviewed_zig_without_sources_is_not_tied_to_a_manifest(self) -> None:
        # The next Zig is reviewed (installable, its LICENSE bundled) before the
        # ghostty-next gitlink moves to it; the shipped Zig stays the one that
        # lists ghostty-next.
        self.fx.add_zig("0.17.0", [])
        manifest = self.fx.load()
        self.assertEqual(tn.repo_problems(manifest, self.fx.root), [])
        self.assertEqual(manifest.zig_for("ghostty-next").version, "0.16.0")
        app = self.app_with(b"")
        self.assertEqual(tn.zig_std_problems(manifest, app), [])

    def test_the_gitlink_move_hands_ghostty_next_to_the_new_zig(self) -> None:
        self.fx.add_zig("0.17.0", ["ghostty-next"])
        self.fx.manifest["zig"][0]["ghostty_sources"] = []
        self.fx.write("ghostty-next/build.zig.zon", '.{\n    .minimum_zig_version = "0.17.0",\n}\n')
        manifest = self.fx.load()
        self.assertEqual(tn.repo_problems(manifest, self.fx.root), [])
        self.assertEqual(manifest.zig_for("ghostty-next").version, "0.17.0")

    def test_two_zig_entries_cannot_claim_one_source_or_version(self) -> None:
        self.fx.add_zig("0.17.0", ["ghostty-next"])
        with self.assertRaises(tn.ManifestError):
            self.fx.load()
        self.fx.manifest["zig"][1]["ghostty_sources"] = []
        self.fx.manifest["zig"][1]["version"] = self.fx.manifest["zig"][1]["ci_version"] = "0.16.0"
        with self.assertRaises(tn.ManifestError):
            self.fx.load()

    def test_no_entry_for_ghostty_next_has_no_shipped_zig(self) -> None:
        self.fx.manifest["zig"][0]["ghostty_sources"] = []
        with self.assertRaises(tn.ManifestError):
            self.fx.load().zig_for("ghostty-next")

    def test_a_stored_text_must_match_its_sha256(self) -> None:
        (self.fx.texts / "zig-0.16.0/LICENSE").write_bytes(b"edited\n")
        problems = tn.repo_problems(self.fx.load(), self.fx.root)
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("zig-0.16.0/LICENSE", problems[0])
        self.assertIn("sha256", problems[0])

    def test_manifest_rejects_unknown_keys_and_a_bad_commit(self) -> None:
        self.fx.manifest["rust"][0]["extra"] = 1
        with self.assertRaises(tn.ManifestError):
            self.fx.load()
        del self.fx.manifest["rust"][0]["extra"]
        self.fx.manifest["rust"][0]["rustc_commit"] = "abc"
        with self.assertRaises(tn.ManifestError):
            self.fx.load()

    # Bundle -------------------------------------------------------------------

    def app_with(self, binary: bytes) -> Path:
        app = self.fx.root / "x.app"
        (app / "Contents/Resources/bin").mkdir(parents=True, exist_ok=True)
        (app / "Contents/Resources/bin/tool").write_bytes(binary)
        tn.install(self.fx.load(), app / "Contents/Resources")
        return app

    def test_install_copies_every_text_under_the_bundle_dir(self) -> None:
        # Zig's LICENSE as is; Rust's COPYRIGHT-library.html gzip-compressed,
        # decompressing to the reviewed bytes.
        app = self.app_with(b"")
        bundled = app / "Contents/Resources/toolchain-licenses"
        expected = {rel + (".gz" if rel.startswith("rust-") else ""): data for rel, data in self.fx.files.items()}
        self.assertEqual(
            sorted(p.relative_to(bundled).as_posix() for p in bundled.rglob("*") if p.is_file()),
            sorted(expected),
        )
        for rel, data in expected.items():
            raw = (bundled / rel).read_bytes()
            self.assertEqual(gzip.decompress(raw) if rel.endswith(".gz") else raw, data)

    def test_install_is_deterministic(self) -> None:
        # gzip with no name and mtime 0: the same bytes on every build, so a
        # signed bundle does not change when nothing else did.
        first = self.app_with(b"") / "Contents/Resources/toolchain-licenses/rust-1.95.0/COPYRIGHT-library.html.gz"
        before = first.read_bytes()
        self.assertEqual(before[4:8], b"\0\0\0\0")
        self.app_with(b"")
        self.assertEqual(first.read_bytes(), before)

    def test_rust_std_fails_on_an_uncompressed_or_corrupt_bundled_text(self) -> None:
        binary = b"/rustc/" + COMMIT_A.encode() + b"/library/a.rs"
        app = self.app_with(binary)
        gz = app / "Contents/Resources/toolchain-licenses/rust-1.95.0/COPYRIGHT-library.html.gz"
        gz.write_bytes(b"not gzip")
        [problem] = tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool")
        self.assertIn("not a readable gzip", problem)
        gz.write_bytes(gzip.compress(b"<html>edited</html>\n"))
        [problem] = tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool")
        self.assertIn("differs from the reviewed text", problem)
        # The plain text in place of the .gz is not what the bundle ships.
        gz.unlink()
        (gz.parent / "COPYRIGHT-library.html").write_bytes(self.fx.files["rust-1.95.0/COPYRIGHT-library.html"])
        [problem] = tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool")
        self.assertIn("COPYRIGHT-library.html.gz is not bundled", problem)

    def test_install_replaces_an_old_tree(self) -> None:
        stale = self.fx.root / "x.app/Contents/Resources/toolchain-licenses/rust-1.80.0/COPYRIGHT-library.html"
        stale.parent.mkdir(parents=True)
        stale.write_text("old\n")
        self.app_with(b"")
        self.assertFalse(stale.exists())

    def test_install_reuses_unchanged_files_and_repairs_corrupt_entries(self) -> None:
        import os
        from unittest import mock

        manifest = self.fx.load()
        resources = self.fx.root / "inc.app/Contents/Resources"
        dest = tn.install(manifest, resources)
        gz = dest / "rust-1.95.0/COPYRIGHT-library.html.gz"
        zig_lic = dest / "zig-0.16.0/LICENSE"
        old_time = 1_600_000_000
        os.utime(gz, (old_time, old_time))
        os.utime(zig_lic, (old_time, old_time))
        stale_file = dest / "rust-1.95.0/obsolete.txt"
        stale_file.write_text("stale\n")
        stale_dir = dest / "rust-1.70.0"
        stale_dir.mkdir()
        (stale_dir / "COPYRIGHT-library.html.gz").write_bytes(b"old")

        # Warm rerun skips gzip.compress for unchanged entries, preserves mtimes, and prunes stale paths.
        with mock.patch.object(tn.gzip, "compress", side_effect=AssertionError("unexpected gzip.compress on warm rerun")):
            tn.install(manifest, resources)
        self.assertEqual(int(gz.stat().st_mtime), old_time)
        self.assertEqual(int(zig_lic.stat().st_mtime), old_time)
        self.assertFalse(stale_file.exists())
        self.assertFalse(stale_dir.exists())

        # Corrupt .gz is rewritten cleanly on the next install.
        gz.write_bytes(b"corrupt")
        tn.install(manifest, resources)
        self.assertEqual(gzip.decompress(gz.read_bytes()), self.fx.files["rust-1.95.0/COPYRIGHT-library.html"])

        # Valid gzip header with corrupt deflate stream (raises zlib.error) is also repaired cleanly.
        gz.write_bytes(b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xff\xff\xff")
        tn.install(manifest, resources)
        self.assertEqual(gzip.decompress(gz.read_bytes()), self.fx.files["rust-1.95.0/COPYRIGHT-library.html"])

    def test_install_refuses_a_text_that_does_not_match(self) -> None:
        (self.fx.texts / "rust-1.95.0/COPYRIGHT-library.html").write_bytes(b"edited\n")
        with self.assertRaises(tn.ManifestError):
            tn.install(self.fx.load(), self.fx.root / "out")

    def test_rust_std_follows_the_rustc_commit_inside_the_binary(self) -> None:
        binary = b"\0panicked at /rustc/" + COMMIT_A.encode() + b"/library/core/src/option.rs\0"
        app = self.app_with(binary)
        self.assertEqual(tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool"), [])

    def test_rust_std_fails_for_an_unreviewed_toolchain(self) -> None:
        binary = b"/rustc/" + ("c" * 40).encode() + b"/library/std/src/rt.rs"
        app = self.app_with(binary)
        [problem] = tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool")
        self.assertIn("c" * 40, problem)
        self.assertIn("toolchains.json", problem)

    def test_rust_std_needs_the_bundled_text_of_every_linked_toolchain(self) -> None:
        binary = b"/rustc/" + COMMIT_A.encode() + b"/library/a.rs\0/rustc/" + COMMIT_B.encode() + b"/library/b.rs"
        app = self.app_with(binary)
        (app / "Contents/Resources/toolchain-licenses/rust-1.88.0/COPYRIGHT-library.html.gz").unlink()
        [problem] = tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool")
        self.assertIn("rust-1.88.0/COPYRIGHT-library.html.gz", problem)

    def test_rust_std_fails_when_the_binary_names_no_rustc_commit(self) -> None:
        app = self.app_with(b"no rust here")
        [problem] = tn.rust_std_problems(self.fx.load(), app, "Contents/Resources/bin/tool")
        self.assertIn("/rustc/", problem)

    def test_zig_std_needs_every_reviewed_zig_text(self) -> None:
        app = self.app_with(b"")
        self.assertEqual(tn.zig_std_problems(self.fx.load(), app), [])
        (app / "Contents/Resources/toolchain-licenses/zig-0.16.0/LICENSE").write_bytes(b"edited\n")
        [problem] = tn.zig_std_problems(self.fx.load(), app)
        self.assertIn("zig-0.16.0/LICENSE", problem)

    # The shipped manifest -------------------------------------------------------

    def test_shipped_manifest_loads_and_its_texts_match(self) -> None:
        manifest = tn.load()
        self.assertEqual(tn.text_problems(manifest), [])
        rust = {e.version: e for e in manifest.rust}
        self.assertIn("cmux-tui/rust-toolchain.toml", rust["1.95.0"].toolchain_files)
        self.assertIn("first-party-apps/cloud/server/rust-toolchain.toml", rust["1.95.0"].toolchain_files)
        self.assertIn("Native/DiffSidecar/rust-toolchain.toml", rust["1.98.1"].toolchain_files)
        self.assertEqual(rust["1.95.0"].rustc_commit, "59807616e1fa2540724bfbac14d7976d7e4a3860")
        self.assertEqual(rust["1.95.0"].sha256, "90567e2718bf7fd65a71a3a43c5596488e80e5f51ed02bfea6fec54458b5f3d1")
        zig = {e.version: e for e in manifest.zig}
        # 0.17.0 builds the shipped ghostty-next since the upstream sync
        # (manaflow-ai/ghostty-next#74); 0.16.0 stays reviewed for the classic
        # ghostty submodule, which no cmux-next binary links.
        self.assertEqual(sorted(zig), ["0.16.0", "0.17.0"])
        for version, entry in zig.items():
            self.assertEqual(entry.ci_version, version)
        self.assertIs(manifest.zig_for("ghostty-next"), zig["0.17.0"])
        self.assertEqual(zig["0.16.0"].ghostty_sources, [])
        self.assertEqual(zig["0.17.0"].sha256, "5c537d6853e005298a285d508cff9ac7192cea23576c840d485b2b586a7ff177")

    def test_shipped_rust_ties_hold_for_this_checkout(self) -> None:
        # The Zig half needs the Ghostty submodules; CI initializes them.
        manifest = tn.load()
        self.assertEqual(tn.rust_toolchain_problems(manifest, ROOT), [])


if __name__ == "__main__":
    unittest.main()
