#!/usr/bin/env python3
"""A miss of the whole-graph memo re-dumps only the packages whose inputs changed (swiftpm_prefetch_binary_artifacts.py
memo_dump_package). Every local package was re-dumped before: 43 s on the NIGHTLY publisher for one changed pin file."""

from __future__ import annotations

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import swiftpm_prefetch_binary_artifacts as prefetch  # by name: one module object (tests/test_script_module_loads.py)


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


    def test_cross_job_directory_reuses_graph_and_dump_memos_with_zero_false_hits(self):
        # First job checkout under base/job-1/{App,Lib} populates the shared store.
        job1 = self.base / "job-1"
        job2 = self.base / "job-2"
        for job in (job1, job2):
            for name in ("App", "Lib"):
                (job / name).mkdir(parents=True)
                (job / name / "Package.swift").write_text(f"// {name}\n")
            (job / "App" / "pin.json").write_text('{"v": 1}')

        def fake_job_dump(path, swift="swift", env=None):
            pkg = Path(path)
            self.dumped.append(f"{pkg.parent.name}/{pkg.name}")
            if pkg.name == "App":
                pin = json.loads((pkg / "pin.json").read_text())["v"]
                return {
                    "dependencies": [{"fileSystem": [{"path": str((pkg.parent / "Lib").resolve())}]}],
                    "targets": [{"type": "binary", "url": f"https://example.invalid/app-{pin}.zip",
                                 "checksum": f"{pin:064x}"}],
                }
            lib_ver = (pkg / "Package.swift").read_text().strip()
            cs = "b" * 64 if "v2" in lib_ver else "a" * 64
            return {"dependencies": [], "targets": [{"type": "binary", "url": f"https://example.invalid/lib-{cs[:4]}.zip",
                                                     "checksum": cs}]}

        with mock.patch.object(prefetch, "dump_package", side_effect=fake_job_dump), \
                mock.patch.object(prefetch, "toolchain_identity", return_value="swift 6.3"):
            first = prefetch.memo_graph_artifacts(job1 / "App", self.store)
            self.assertEqual(sorted(self.dumped), ["job-1/App", "job-1/Lib"])

            # Identical checkout in a different ephemeral job directory (job-2) hits the whole graph memo (0 dumps!).
            self.dumped.clear()
            second = prefetch.memo_graph_artifacts(job2 / "App", self.store)
            self.assertEqual(second, first)
            self.assertEqual(self.dumped, [], "cross-job identical checkout must hit whole graph memo")

            # Mutating ONLY a dependency (job-2/Lib) invalidates the graph memo (zero false hit!) and re-dumps ONLY Lib.
            (job2 / "Lib" / "Package.swift").write_text("// Lib v2\n")
            self.dumped.clear()
            third = prefetch.memo_graph_artifacts(job2 / "App", self.store)
            self.assertEqual(self.dumped, ["job-2/Lib"], "only the changed dependency should be re-dumped across job dirs")
            self.assertIn((f"https://example.invalid/lib-bbbb.zip", "b" * 64), third)
            self.assertIn(("https://example.invalid/app-1.zip", f"{1:064x}"), third)

    def test_ci_target_graph_and_markdown_edits_do_not_bust_memo(self):
        (self.app / "ci-target-graph.json").write_text('{"targets": {"A": []}}')
        (self.app / "README.md").write_text("v1\n")
        first = self.walk()
        self.assertEqual(sorted(self.dumped), ["App", "Lib"])
        self.dumped.clear()
        (self.app / "ci-target-graph.json").write_text('{"targets": {"A": ["B"]}}')
        (self.app / "README.md").write_text("v2\n")
        second = self.walk()
        self.assertEqual(second, first)
        self.assertEqual(self.dumped, [], "non-manifest metadata edits must not invalidate graph or dump memo")

    def test_dump_package_strips_volatile_ci_env_and_keeps_manifest_reads(self):
        (self.app / "Package.swift").write_text(
            '// swift-tools-version: 6.0\nlet linux = ProcessInfo.processInfo.environment["CMUX_SWIFTPM_TARGET_LINUX"] == "1"\n'
        )
        with mock.patch.dict(os.environ, {
            "GITHUB_RUN_ID": "99999",
            "CMUX_CI_STEP_KEY": "step-abc",
            "CI_STEP_DEADLINE": "1234567890",
            "CI_TOOLS": "/tmp/tools",
            "CMUX_SWIFTPM_TARGET_LINUX": "1",
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
        }, clear=False):
            env = prefetch._dump_package_env(self.app, {"CUSTOM_FLAG": "yes"})
        self.assertNotIn("GITHUB_RUN_ID", env)
        self.assertNotIn("CMUX_CI_STEP_KEY", env)
        self.assertNotIn("CI_STEP_DEADLINE", env)
        self.assertNotIn("CI_TOOLS", env)
        self.assertEqual(env.get("CMUX_SWIFTPM_TARGET_LINUX"), "1")
        self.assertEqual(env.get("DEVELOPER_DIR"), "/Applications/Xcode.app/Contents/Developer")
        self.assertEqual(env.get("CUSTOM_FLAG"), "yes")


if __name__ == "__main__":
    unittest.main()
