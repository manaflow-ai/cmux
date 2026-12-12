#!/usr/bin/env python3
"""scripts/cmux-next/browser-host-release.py: what a cmux-browser-host release ships.

Every archive must carry, beside bin/cmux-browser-host, the GPL-3.0-or-later
LICENSE of the repository and the generated third-party notices of the Linux
binary; the release notes must link the exact source commit.
"""

from __future__ import annotations

import importlib.util
import io
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/browser-host-release.py"
NOTICES = b"# Third-party notices (fixture)\n"
SHA = "0123456789abcdef0123456789abcdef01234567"


def load():
    spec = importlib.util.spec_from_file_location("browser_host_release", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PackageTest(unittest.TestCase):
    def test_archive_holds_binary_license_and_notices(self):
        release = load()
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "cmux-browser-host"
            binary.write_bytes(b"\x7fELF fake")
            notices = Path(tmp) / "THIRD_PARTY_LICENSES.linux.md"
            notices.write_bytes(NOTICES)
            archive = release.package(
                str(binary), "0.1.0", "x86_64-unknown-linux-gnu", str(Path(tmp) / "dist"), str(notices))
            with tarfile.open(archive, "r:gz") as tar:
                names = sorted(tar.getnames())
                self.assertEqual(names, ["LICENSE", "THIRD_PARTY_LICENSES.md", "bin", "bin/cmux-browser-host"])
                self.assertEqual(tar.extractfile("bin/cmux-browser-host").read(), b"\x7fELF fake")
                self.assertEqual(tar.extractfile("LICENSE").read(), (ROOT / "LICENSE").read_bytes())
                self.assertEqual(tar.extractfile("THIRD_PARTY_LICENSES.md").read(), NOTICES)
                self.assertEqual(tar.getmember("bin/cmux-browser-host").mode, 0o755)
                self.assertEqual(tar.getmember("LICENSE").mode, 0o644)

    def test_license_is_the_gpl_text(self):
        text = (ROOT / "LICENSE").read_text(encoding="utf-8")
        self.assertIn("GPL-3.0-or-later", text)
        self.assertIn("GNU GENERAL PUBLIC LICENSE\n                       Version 3, 29 June 2007", text)

    def test_same_binary_gives_same_archive(self):
        release = load()
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "cmux-browser-host"
            binary.write_bytes(b"same")
            notices = Path(tmp) / "notices.md"
            notices.write_bytes(NOTICES)
            a = Path(release.package(str(binary), "0.1.0", "aarch64-unknown-linux-gnu", str(Path(tmp) / "a"), str(notices))).read_bytes()
            b = Path(release.package(str(binary), "0.1.0", "aarch64-unknown-linux-gnu", str(Path(tmp) / "b"), str(notices))).read_bytes()
            self.assertEqual(a, b)


class NotesTest(unittest.TestCase):
    def test_notes_link_the_source_commit(self):
        release = load()
        notes = release.notes("0.1.0", SHA, "manaflow-ai/cmux", "2.31")
        self.assertIn(f"https://github.com/manaflow-ai/cmux/commit/{SHA}", notes)
        self.assertIn("glibc >= 2.31", notes)
        self.assertIn("LICENSE", notes)
        self.assertIn("THIRD_PARTY_LICENSES.md", notes)

    def test_notes_refuse_a_short_sha(self):
        release = load()
        with self.assertRaises(SystemExit):
            release.notes("0.1.0", SHA[:12], "manaflow-ai/cmux", "2.31")


class ReleaseVersionTest(unittest.TestCase):
    """A host-only release keeps the binary on the one cmux-next version (check-version-surfaces)."""

    def crate(self, tmp: str, package_extra: str = "") -> Path:
        root = Path(tmp)
        (root / "Cargo.toml").write_text('[workspace]\nmembers = ["h"]\n[workspace.package]\nversion = "1.0.0"\n')
        (root / "h").mkdir()
        cargo = root / "h/Cargo.toml"
        cargo.write_text(f'[package]\nname = "cmux-browser-host"\nversion.workspace = true\n{package_extra}')
        return cargo

    def test_without_a_revision_the_release_is_the_crate_version(self):
        release = load()
        with tempfile.TemporaryDirectory() as tmp:
            cargo = self.crate(tmp)
            self.assertEqual(release.release_version(cargo), "1.0.0")
            self.assertEqual(release.tag_version("cmux-browser-host-v1.0.0", str(cargo)), "1.0.0")

    def test_a_revision_names_the_release_and_the_tag_must_match_it(self):
        release = load()
        with tempfile.TemporaryDirectory() as tmp:
            cargo = self.crate(tmp, "[package.metadata.cmux-release]\nrevision = 1\n")
            self.assertEqual(release.crate_version(cargo), "1.0.0")
            self.assertEqual(release.release_version(cargo), "1.0.0-r1")
            self.assertEqual(release.tag_version("cmux-browser-host-v1.0.0-r1", str(cargo)), "1.0.0-r1")
            for tag in ("cmux-browser-host-v1.0.0", "cmux-browser-host-v1.0.1", "cmux-browser-host-v1.0.0-r2"):
                with self.assertRaises(SystemExit):
                    release.tag_version(tag, str(cargo))

    def test_archives_entries_and_notes_take_a_revision(self):
        release = load()
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "cmux-browser-host"
            binary.write_bytes(b"\x7fELF")
            notices = Path(tmp) / "notices.md"
            notices.write_bytes(NOTICES)
            archives = [str(release.package(str(binary), "1.0.0-r1", target, tmp, str(notices)))
                        for target in release.TARGETS]
            self.assertTrue(archives[0].endswith("cmux-browser-host-1.0.0-r1-x86_64-unknown-linux-gnu.tar.gz"))
            entries = release.entries("https://example.test/r", "1.0.0-r1", archives)
            self.assertEqual({e["version"] for e in entries["packages"]}, {"1.0.0-r1"})
            self.assertIn("cmux-browser-host 1.0.0-r1 for Linux", release.notes("1.0.0-r1", SHA, "manaflow-ai/cmux", "2.31"))

    def test_the_crate_carries_the_next_host_release(self):
        # Workspace moved to 2.0.0; the 1.0.0-r1 revision was dropped so the next host release is 2.0.0.
        release = load()
        self.assertEqual(release.release_version(ROOT / "cmux-tui/crates/cmux-browser-host/Cargo.toml"), "2.0.0")


if __name__ == "__main__":
    unittest.main()
