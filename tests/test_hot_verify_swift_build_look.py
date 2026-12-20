"""A Swift-only change gets a look: the fleet builds the head's app, and the look records it for cmux/ui-proof.

2026-11-27: cmux#62345 and cmux#61438 (Swift into feat-cmux-next) could get no look. command_look returned
needs-build for every Swift plan, so no record was posted and cmux/ui-proof stayed pending on each Swift PR.

    python3 tests/test_hot_verify_swift_build_look.py
"""
from __future__ import annotations

import os
import sys
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
hv = _script_module.load(ROOT / "scripts/cmux-next/hot-verify.py", "hot_verify_swift_look")

HEAD = "c" * 40
CEF_SOURCES = [
    "Packages/macOS/CmuxNext/CEFShim/src/artifact_page.h",
    "Packages/macOS/CmuxNext/CEFShim/src/cmux_page_path.h",
    "Packages/macOS/CmuxNext/CEFShim/src/shim_page_scheme.mm",
    "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h",
]


def plan(build: dict) -> dict:
    return {"needs_build": True, "build": build}


class CanBuild(unittest.TestCase):
    def test_cef_sources_need_a_complete_app(self):
        for path in CEF_SOURCES:
            with self.subTest(path=path):
                self.assertTrue(hv.can_build_swift_app(plan({"Swift, resources or manifests": [path]})))
        self.assertTrue(hv.can_build_swift_app(plan({"Swift": ["Sources/A.swift"],
                                                  "Swift, resources or manifests": CEF_SOURCES})))

    def test_cef_admission_excludes_other_native_inputs(self):
        for path in ("Packages/macOS/CmuxNext/CEFShim/config.json",
                     "Packages/macOS/CmuxNext/CEFShim/src/build.sh",
                     "Packages/macOS/CmuxNext/CEFShim/src/nested/uncompiled.mm",
                     "Packages/macOS/CmuxNext/CEFShim/src/../other.mm",
                     "Packages/macOS/CmuxNext/Other/src/shim.mm",
                     "scripts/cmux-next/build-cef-shim.sh"):
            with self.subTest(path=path):
                self.assertFalse(hv.can_build_swift_app(plan({"Swift, resources or manifests": [path]})))

    def test_swift_alone_builds(self):
        self.assertTrue(hv.can_build_swift_app(plan({"Swift": ["Sources/A.swift"]})))

    def test_a_strings_catalog_beside_swift_builds(self):
        self.assertTrue(hv.can_build_swift_app(plan({"Swift": ["Sources/A.swift"],
                                                     "strings": ["Resources/Localizable.xcstrings"]})))

    def test_bundled_resource_data_builds(self):
        # cmux#47278: only Resources/theme-files/*.json (Rust and web beside it) got no look and no proof record.
        themes = ["Resources/theme-files/sakura.json", "Resources/theme-files/sumi.json"]
        self.assertTrue(hv.can_build_swift_app(plan({"Swift, resources or manifests": themes})))
        self.assertTrue(hv.can_build_swift_app(plan({"Swift, resources or manifests": [
            "Packages/macOS/CmuxNext/Tests/T.swift", *themes, "Packages/X/Sources/X/Resources/icon.png"]})))
        for path in ("Resources/Info.plist", "Resources/cmux.entitlements", "Resources/bin/cmux",
                     "Resources/shell-integration.sh", "Resources/.DS_Store", "theme-files/sakura.json"):
            with self.subTest(path=path):
                self.assertFalse(hv.can_build_swift_app(plan({"Swift, resources or manifests": [path]})))

    def test_bundled_helper_rust_beside_swift_builds(self):
        # cmux#38466: Swift plus a new crate a bundled helper uses (Cargo.lock) got no look at all.
        self.assertTrue(hv.can_build_swift_app(plan({"Swift": ["Sources/A.swift"],
                                                     hv.HELPERS_REASON: ["cmux-tui/Cargo.lock"]})))
        self.assertFalse(hv.can_build_swift_app(plan({"Swift": ["Sources/A.swift"], hv.HELPERS_REASON: []})))

    def test_a_package_manifest_builds(self):
        # cmux#64204: a complete fleet app carries the head's package manifests, so they build (no NIGHTLY swap can).
        self.assertTrue(hv.can_build_swift_app(plan({"Swift": ["Package.swift"]})))
        self.assertTrue(hv.can_build_swift_app(plan({"Swift, resources or manifests": ["Packages/App/Package.swift"]})))

    def test_another_reason_does_not(self):
        self.assertFalse(hv.can_build_swift_app(plan({"strings": ["Sources/A.swift"]})))
        self.assertFalse(hv.can_build_swift_app(plan({"Swift": ["A.swift"], "Rust FFI": ["x.h"]})))
        self.assertFalse(hv.can_build_swift_app({"needs_build": False, "build": {"Swift": ["A.swift"]}}))


class SwapCarries(unittest.TestCase):
    def test_cef_sources_cannot_ride_a_swift_swap(self):
        for path in CEF_SOURCES:
            with self.subTest(path=path):
                self.assertFalse(hv.swap_carries(plan({"Swift": ["Sources/A.swift"],
                                                      "Swift, resources or manifests": [path]})))

    # 2026-11-28: a Swift PR's look on a fleet Mac (scripts/measure/ui-proof-look.sh) swaps the head's Swift into
    # NIGHTLY's copy (look --head-app): it carries Swift, manifests, resources and strings, and nothing a helper or the
    # FFI needs; the rust and web layers go in after it.
    def test_swift_manifests_and_strings_swap(self):
        self.assertTrue(hv.swap_carries(plan({"Swift": ["A.swift"], "Swift, resources or manifests": ["Package.swift"],
                                              "strings": ["L.xcstrings"]})))

    def test_helpers_ffi_or_no_build_do_not(self):
        self.assertFalse(hv.swap_carries(plan({"Swift": ["A.swift"], hv.HELPERS_REASON: ["cmux-tui/Cargo.lock"]})))
        self.assertFalse(hv.swap_carries(plan({"Swift": ["A.swift"], "Rust the app links (FFI)": ["x.rs"]})))
        self.assertFalse(hv.swap_carries({"needs_build": False, "build": {}}))


class RecordsABuiltLook(unittest.TestCase):
    def run_recorded(self, receipt: dict, code: int, no_post: bool = False):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "receipt.json").write_text(json.dumps(receipt))
            args = SimpleNamespace(record=True, pr=1, out=d, repo_slug="manaflow-ai/cmux", repo=str(ROOT),
                                   no_post=no_post)
            ran = mock.Mock(return_value=SimpleNamespace(returncode=0, stdout="", stderr=""))
            fake_verdict = SimpleNamespace(build_record=lambda *a, **k: {"verdict": "pass"},
                                           summary=lambda r: "", rerun_gate=lambda *a: "gate rerun")
            with mock.patch.object(hv, "command_look", return_value=code), \
                    mock.patch.object(hv.subprocess, "run", ran), \
                    mock.patch.object(hv, "commit_time", return_value=None), \
                    mock.patch.dict("sys.modules", {"ui_proof_verdict": fake_verdict,
                                                    "proof_record": SimpleNamespace(render=lambda r, s: "x")}):
                self.assertEqual(hv.command_look_recorded(args), code)
            if no_post:
                self.assertEqual((out / "proof-record.md").read_text(), "x")
            return [c for c in ran.call_args_list if c.args and c.args[0][:3] == ["gh", "pr", "comment"]]

    def test_a_built_app_look_with_no_hot_layers_posts(self):
        posted = self.run_recorded({"plan": {"head": HEAD, "layers": []}, "errors": [],
                                    "applied": {"app": {"commit": HEAD}}}, hv.EXIT_LOOKED)
        self.assertEqual(len(posted), 1)

    def test_no_post_writes_the_record_and_posts_nothing(self):
        # A fleet step has no GitHub token: it writes proof-record.md and its caller posts it.
        posted = self.run_recorded({"plan": {"head": HEAD, "layers": ["rust"]}, "errors": [],
                                    "applied": {"app": {"commit": HEAD}}}, hv.EXIT_LOOKED, no_post=True)
        self.assertEqual(posted, [])

    def test_a_refused_build_posts_nothing(self):
        posted = self.run_recorded({"plan": {"head": HEAD, "layers": []}, "errors": ["needs a build"]},
                                   hv.EXIT_NEEDS_BUILD)
        self.assertEqual(posted, [])


if __name__ == "__main__":
    unittest.main()
