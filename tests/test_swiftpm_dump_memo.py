#!/usr/bin/env python3
"""A miss of the whole-graph memo re-dumps only the packages whose inputs changed (swiftpm_prefetch_binary_artifacts.py
memo_dump_package). Every local package was re-dumped before: 43 s on the NIGHTLY publisher for one changed pin file."""

from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("prefetch", ROOT / "scripts" / "ci" / "swiftpm_prefetch_binary_artifacts.py")
prefetch = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prefetch)


class DumpMemoTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name)
        self.store = self.base / "store"
        self.app = self.base / "App"
        self.lib = self.base / "Lib"
        for package in (self.app, self.lib):
            package.mkdir()
            (package / "Package.swift").write_text(f"// {package.name}\n")
        (self.app / "pin.json").write_text('{"v": 1}')
        self.dumped: list[str] = []

    def fake_dump(self, path, swift="swift", env=None):
        self.dumped.append(Path(path).name)
        if Path(path).name == "App":
            pin = json.loads((Path(path) / "pin.json").read_text())["v"]
            return {"dependencies": [{"fileSystem": [{"path": str(self.lib)}]}],
                    "targets": [{"type": "binary", "url": f"https://example.invalid/app-{pin}.zip",
                                 "checksum": f"{pin:064x}"}]}
        return {"dependencies": [], "targets": [{"type": "binary", "url": "https://example.invalid/lib.zip",
                                                 "checksum": "a" * 64}]}

    def walk(self):
        with mock.patch.object(prefetch, "dump_package", side_effect=self.fake_dump), \
                mock.patch.object(prefetch, "toolchain_identity", return_value="swift 6.3"):
            return prefetch.memo_graph_artifacts(self.app, self.store)

    def test_a_changed_pin_redumps_only_its_package(self):
        first = self.walk()
        self.assertEqual(sorted(self.dumped), ["App", "Lib"])
        self.assertIn(("https://example.invalid/lib.zip", "a" * 64), first)
        self.dumped.clear()
        self.assertEqual(self.walk(), first)
        self.assertEqual(self.dumped, [], "an unchanged graph is answered whole from the store")
        (self.app / "pin.json").write_text('{"v": 2}')
        second = self.walk()
        self.assertEqual(self.dumped, ["App"])
        self.assertIn(("https://example.invalid/app-2.zip", f"{2:064x}"), second)
        self.assertIn(("https://example.invalid/lib.zip", "a" * 64), second)

    def test_without_a_toolchain_identity_every_package_is_dumped(self):
        with mock.patch.object(prefetch, "dump_package", side_effect=self.fake_dump):
            prefetch.memo_dump_package(self.lib, self.store, identity=None)
            prefetch.memo_dump_package(self.lib, self.store, identity=None)
        self.assertEqual(self.dumped, ["Lib", "Lib"])


if __name__ == "__main__":
    unittest.main()
