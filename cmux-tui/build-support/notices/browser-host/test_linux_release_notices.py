#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for linux_release_notices.py (stdlib unittest; no cargo, no network)."""

from __future__ import annotations

import io
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import linux_release_notices as notices  # noqa: E402

CRATES = "## Rust crates (fixture)\n\n- **rquickjs-sys 0.14.0**: MIT.\n"


def run(argv: list[str]) -> int:
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
        return notices.main(argv, crates=lambda cache, tag: CRATES)


class ComposeTest(unittest.TestCase):
    def test_sections(self):
        text = notices.compose(CRATES, notices.load_inputs())
        for needle in (
            "bin/cmux-browser-host",
            "x86_64-unknown-linux-gnu",
            "aarch64-unknown-linux-gnu",
            "GPL-3.0-or-later",
            "## Rust standard library (rustc ",
            "COPYRIGHT-library.html",
            "compiler_rt",
            "musl",
            "glibc",
            "`vendor/acorn.js`",
            "`vendor/playwright-injected.js`",
            "`vendor/playwright-locator-utils.js`",
            "Apache License",
            "Copyright (c) Microsoft Corporation",
            CRATES.strip(),
        ):
            self.assertIn(needle, text)

    def test_source_tag_is_the_release_tag(self):
        # The release version: the crate version plus its cmux-release revision, if any.
        self.assertEqual(notices.source_tag(), f"cmux-browser-host-v{notices.release_version()}")
        self.assertTrue(notices.release_version().startswith(notices.crate_version()))

    def test_crate_version_resolves_the_workspace_version(self):
        # The crate takes `version.workspace = true`; the notices name the release
        # version (cmux-browser-host-vX.Y.Z), never the TOML table.
        self.assertRegex(notices.crate_version(), r"^[0-9]+\.[0-9]+\.[0-9]+$")


class CheckTest(unittest.TestCase):
    def test_check_fails_when_stale_and_passes_when_current(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "notices.md"
            out.write_text("stale\n", encoding="utf-8")
            self.assertEqual(run(["--check", "--out", str(out)]), 1)
            self.assertEqual(out.read_text(encoding="utf-8"), "stale\n")
            self.assertEqual(run(["--out", str(out)]), 0)
            self.assertEqual(run(["--check", "--out", str(out)]), 0)

    def test_check_fails_when_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(run(["--check", "--out", str(Path(tmp) / "absent.md")]), 1)


class FetchCratesTest(unittest.TestCase):
    def test_repairs_incomplete_cached_crate_directory_missing_cargo_toml(self):
        import hashlib
        import tarfile
        from unittest import mock

        sys.path.insert(0, str(HERE.parent))
        import fetch_crates

        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as archive:
            manifest = b'[package]\nname = "base64"\nversion = "0.22.1"\nlicense = "MIT"\n'
            info = tarfile.TarInfo("base64-0.22.1/Cargo.toml")
            info.size = len(manifest)
            archive.addfile(info, io.BytesIO(manifest))
        crate_bytes = buf.getvalue()
        checksum = hashlib.sha256(crate_bytes).hexdigest()

        class FakeResponse:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self):
                return crate_bytes

        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            pkg = {"name": "base64", "version": "0.22.1", "checksum": checksum}
            dest = fetch_crates.crate_dir(cache, pkg)
            # Simulate a broken/empty directory restored from an interrupted cache.
            dest.mkdir(parents=True)
            self.assertFalse(fetch_crates.is_complete_crate(dest))
            with mock.patch.object(fetch_crates.urllib.request, "urlopen", return_value=FakeResponse()) as open_url:
                fetch_crates.fetch_crate(cache, pkg)
                self.assertEqual(open_url.call_count, 1)
                self.assertTrue(fetch_crates.is_complete_crate(dest))
                # Second call is a cache hit and does not re-download.
                fetch_crates.fetch_crate(cache, pkg)
                self.assertEqual(open_url.call_count, 1)


if __name__ == "__main__":
    unittest.main()
