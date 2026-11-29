#!/usr/bin/env python3
"""scripts/cmux-next/check-app-ffi-manifest.py: the pre-push gate refuses a manifest the FFI re-pin cannot rewrite.

2026-11-29: #43444 ended Package.swift's targets list `] + [appFFI, .plugin(...)]`, and every app-ffi-repin.yml run
after it failed (run 46236175223) until the line was put back.
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/cmux-next/check-app-ffi-manifest.py"
GATE = ROOT / "scripts/cmux-next/prepush-gate.py"
PKG = "Packages/macOS/CmuxNext"
CANONICAL_END = "    ] + [appFFI]\n"
PLUGIN_END = ('    ] + [appFFI, .plugin(name: "DeviceGlyphGeneratorPlugin", capability: .buildTool(), '
              'path: "Plugins/DeviceGlyphGeneratorPlugin")]\n')


class CheckAppFFIManifestTests(unittest.TestCase):
    def setUp(self):
        self.tree = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tree)
        for rel in (f"{PKG}/Package.swift", f"{PKG}/app-ffi-pin.json", "scripts/ci/app_ffi_pin.py"):
            (self.tree / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / rel, self.tree / rel)

    def run_check(self):
        return subprocess.run([sys.executable, "-I", str(CHECK), str(self.tree)], text=True, capture_output=True)

    def test_the_repository_manifest_passes(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_plugin_on_the_target_list_end_line_is_a_finding(self):
        manifest = self.tree / PKG / "Package.swift"
        text = manifest.read_text(encoding="utf-8")
        self.assertEqual(text.count(CANONICAL_END), 1)
        manifest.write_text(text.replace(CANONICAL_END, PLUGIN_END), encoding="utf-8")
        result = self.run_check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("the app FFI re-pin cannot rewrite this manifest", result.stdout)

    def test_a_tree_without_the_reader_gives_no_verdict(self):
        (self.tree / "scripts/ci/app_ffi_pin.py").unlink()
        self.assertEqual(self.run_check().returncode, 2)

    def test_the_gate_runs_it_on_manifest_changes_with_its_inputs_in_the_trees(self):
        gate = GATE.read_text(encoding="utf-8")
        self.assertIn('"{s}/check-app-ffi-manifest.py", "{root}"]', gate)
        context = gate.split("\nCONTEXT = (", 1)[1].split("\n)", 1)[0]
        self.assertIn('PKG + "/app-ffi-pin.json"', context)
        self.assertIn('"scripts/ci/app_ffi_pin.py"', context)


if __name__ == "__main__":
    unittest.main()
