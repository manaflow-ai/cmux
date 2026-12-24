#!/usr/bin/env python3
"""Unit tests for Wave 14 syscall and byte-level CI optimizations."""
from __future__ import annotations

import hashlib
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import affected_tests  # noqa: E402
import background_build  # noqa: E402
import build_result  # noqa: E402
import fast_tier_cargo_route  # noqa: E402
import nightly_release_product_reuse  # noqa: E402
import swift_linux_reach  # noqa: E402
import xcodebuild_noninteractive  # noqa: E402


class BackgroundBuildProcTests(unittest.TestCase):
    def test_group_has_live_members_self_and_mock_fallback(self):
        self.assertTrue(background_build.group_has_live_members(os.getpgrp()))
        # Ensure patched subprocess.run disables the /proc shortcut.
        with mock.patch.object(background_build.subprocess, "run") as m_run:
            self.assertIsNone(background_build._group_has_live_members_proc(os.getpgrp()))
            m_run.assert_not_called()


class BuildResultSinglePassTests(unittest.TestCase):
    def test_pack_check_unpack_single_pass_and_walk_symlink_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "src"
            store = Path(tmp) / "store"
            dest = Path(tmp) / "dst"
            (root / "out" / "nested").mkdir(parents=True)
            bin_file = root / "out" / "nested" / "tool"
            payload = b"cmux-wave14-binary" * 1024
            bin_file.write_bytes(payload)
            bin_file.chmod(0o755)
            expected_sha = hashlib.sha256(payload).hexdigest()

            env = {
                "BUILD_RESULT_COMMIT": "a" * 40,
                "BUILD_RESULT_TREE_KEY": "t" * 40,
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_RUN_ID": "123",
            }
            manifest = build_result.pack(store, "k" * 64, ["out"], root, env)
            self.assertEqual(manifest["files"]["out/nested/tool"]["sha256"], expected_sha)
            self.assertTrue(manifest["files"]["out/nested/tool"]["executable"])
            self.assertEqual(build_result._sha256(bin_file), expected_sha)

            hit, _, commit = build_result.unpack(store, "k" * 64, dest)
            self.assertTrue(hit)
            self.assertEqual(commit, "a" * 40)
            self.assertEqual((dest / "out" / "nested" / "tool").read_bytes(), payload)

            # Symlinks inside a walked directory are still refused with exact message.
            os.symlink(bin_file, root / "out" / "nested" / "badlink")
            with self.assertRaisesRegex(ValueError, "out/nested/badlink is a symlink"):
                build_result._walk(root, ["out"])


class AffectedTestsScandirTests(unittest.TestCase):
    def test_swift_packages_prunes_build_sources_tests_and_native_locks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages" / "DemoPkg"
            (pkg / "Tests" / "DemoTests").mkdir(parents=True)
            (pkg / "Sources" / "Demo").mkdir(parents=True)
            (pkg / ".build" / "checkouts" / "Dep").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
            (pkg / ".build" / "checkouts" / "Dep" / "Package.swift").write_text("// ignored\n")
            (pkg / "Sources" / "Demo" / "Package.swift").write_text("// ignored\n")
            (pkg / "Tests" / "DemoTests" / "Package.swift").write_text("// ignored\n")

            (root / "Native" / "Ghostty" / "target" / "debug").mkdir(parents=True)
            (root / "Native" / "Ghostty" / "Cargo.lock").write_text("version = 3\n")
            (root / "Native" / "Ghostty" / "target" / "debug" / "Cargo.lock").write_text("ignored\n")

            self.assertEqual(affected_tests.swift_packages(root), ["Packages/DemoPkg"])
            self.assertEqual(affected_tests.swift_test_targets(root, "Packages/DemoPkg"), ["DemoTests"])
            self.assertEqual(affected_tests._native_cargo_locks(root), ["Native/Ghostty/Cargo.lock"])


class NightlyProductMembersAndSwiftLinuxReachTests(unittest.TestCase):
    def test_product_members_and_swift_linux_reach_scandir(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            products = root / "products"
            (products / "cmux.app" / "Contents" / "ignored.dSYM").mkdir(parents=True)
            (products / "cmux.app.dSYM" / "nested.dSYM").mkdir(parents=True)
            (products / "PackageFrameworks" / "A.framework.dSYM" / "inner.dSYM").mkdir(parents=True)
            (products / "z.dSYM").write_text("sym\n")
            self.assertEqual(
                nightly_release_product_reuse.product_members(products),
                ["cmux.app", "PackageFrameworks/A.framework.dSYM", "cmux.app.dSYM", "z.dSYM"],
            )

            pkg_a = root / "Packages" / "Alpha"
            pkg_b = root / "Packages" / "Beta"
            (pkg_a / ".build" / "Sub").mkdir(parents=True)
            pkg_b.mkdir(parents=True)
            (pkg_a / "Package.swift").write_text('.package(path: "../Beta")\n')
            (pkg_a / ".build" / "Sub" / "Package.swift").write_text("// pruned\n")
            (pkg_b / "Package.swift").write_text("// leaf\n")
            found = swift_linux_reach.packages(root)
            self.assertEqual(found, {"Packages/Alpha": {"Packages/Beta"}, "Packages/Beta": set()})


class FastTierCargoRouteAndXcodebuildProcTests(unittest.TestCase):
    def test_fast_tier_cargo_route_and_xcodebuild_app_host_pids(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts" / "cmux-next").mkdir(parents=True)
            (root / "scripts" / "cmux-next" / "fast-tier.json").write_text(
                '{"entries": [{"kind": "cargo", "path": "ws", "package": "alpha"}]}\n'
            )
            (root / "ws" / "crates" / "alpha" / "src").mkdir(parents=True)
            (root / "ws" / "crates" / "alpha" / "target").mkdir(parents=True)
            (root / "ws" / "Cargo.toml").write_text('[workspace]\nmembers = ["crates/alpha"]\n')
            (root / "ws" / "crates" / "alpha" / "Cargo.toml").write_text('[package]\nname = "alpha"\nversion = "0.1.0"\n')
            (root / "ws" / "crates" / "alpha" / "src" / "lib.rs").write_text(
                'const X: &str = include_str!("../../../shared.txt");\n'
            )
            (root / "ws" / "crates" / "alpha" / "target" / "ignored.rs").write_text(
                'const Y: &str = include_str!("../../../nope.txt");\n'
            )
            (root / "shared.txt").write_text("hi\n")
            ti = root / 'scripts/cmux-next/cmux-tui-tree-inputs.txt'
            ti.parent.mkdir(parents=True, exist_ok=True)
            ti.write_text("# test inputs\n")
            if sys.version_info >= (3, 11):
                got = fast_tier_cargo_route.graph_inputs(root)
                self.assertIsNotNone(got)
                self.assertIn("shared.txt", got)
                self.assertIn("ws/crates/alpha/", got)

        with mock.patch.object(xcodebuild_noninteractive, "run_bounded") as m_rb:
            self.assertIsNone(xcodebuild_noninteractive._app_host_pids_proc("cmux"))
            m_rb.assert_not_called()
        if sys.platform.startswith("linux"):
            # Spawn a benign sleeper with a unique derived_data marker in argv to verify /proc matching.
            marker = f"/tmp/cmux-wave14-dd-{os.getpid()}"
            arg = f"{marker}/Build/Products/Debug/cmux.app/Contents/MacOS/cmux"
            proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)", arg])
            try:
                pids = xcodebuild_noninteractive.app_host_pids(marker)
                self.assertIn(proc.pid, pids)
            finally:
                proc.terminate()
                proc.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
