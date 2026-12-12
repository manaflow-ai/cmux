#!/usr/bin/env python3
"""Swift package routing shares local manifest reads without changing dependency reach."""
from __future__ import annotations

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import compile_test_plan as compile_plan  # noqa: E402
import select_package_tests as selector  # noqa: E402

BASE = "Packages/macOS/Base"
MIDDLE = "Packages/macOS/Middle"
TOP = "Packages/Shared/Top"
VENDOR = "vendor/shared"
LONER = "Packages/macOS/Loner"


def manifest(root, directory, *dependencies):
    path = root / directory / "Package.swift"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(f'.package(path: "{dep}")\n' for dep in dependencies))


class PackagePlanReuse(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        manifest(self.root, BASE, "../../../vendor/shared")
        manifest(self.root, MIDDLE, "../Base")
        manifest(self.root, TOP, "../../macOS/Middle", "../../../vendor/shared")
        manifest(self.root, VENDOR)
        manifest(self.root, LONER)
        lane = self.root / compile_plan.LANE
        lane.parent.mkdir(parents=True, exist_ok=True)
        lane.write_text("PACKAGES=(\nBase\nMiddle\nTop\nLoner\n)\n")
        self.names = ["Base", "Middle", "Top", "Loner"]

    def assert_one_read_per_manifest(self, read):
        paths = [call.args[1] for call in read.call_args_list]
        self.assertCountEqual(paths, [BASE, MIDDLE, TOP, VENDOR, LONER])

    def test_plan_and_selection_keep_transitive_vendor_dependencies(self):
        for changed in ([VENDOR], [VENDOR + "/Sources/A.swift"]):
            with patch.object(selector, "path_dependencies", wraps=selector.path_dependencies) as read:
                self.assertEqual(compile_plan.plan(self.root, changed),
                                 [(BASE, None), (MIDDLE, None), (TOP, None)])
                self.assert_one_read_per_manifest(read)
            with patch.object(selector, "path_dependencies", wraps=selector.path_dependencies) as read:
                self.assertEqual(selector.select(self.root, self.names, changed), self.names[:3])
                self.assert_one_read_per_manifest(read)

    def test_new_plan_reads_new_manifest_and_cycles_terminate(self):
        # A fresh plan sees changed dependencies even if the same checkout path is reused.
        self.assertEqual(len(compile_plan.plan(self.root, [VENDOR])), 3)
        manifest(self.root, BASE, "../Middle")
        manifest(self.root, TOP, "../../macOS/Middle")
        self.assertEqual(compile_plan.plan(self.root, [VENDOR]), [])
        self.assertEqual(compile_plan.plan(self.root, [BASE + "/Sources/A.swift"]),
                         [(BASE, None), (MIDDLE, None), (TOP, None)])

    def test_cli_discovers_packages_once_and_validates_skip(self):
        changed = self.root / "changed.txt"
        changed.write_text(VENDOR + "\n")
        stdout = io.StringIO()
        with patch.object(compile_plan, "package_dirs", wraps=compile_plan.package_dirs) as dirs, \
             contextlib.redirect_stdout(stdout):
            self.assertEqual(compile_plan.main([
                "--root", str(self.root), "--changed-files", str(changed), "--skip-package", MIDDLE,
            ]), 0)
            dirs.assert_called_once_with(self.root)
        self.assertEqual(stdout.getvalue().splitlines(), [BASE, TOP])


if __name__ == "__main__":
    unittest.main()
