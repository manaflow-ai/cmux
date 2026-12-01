#!/usr/bin/env python3
"""swap_classify: changed paths -> classes, tier and the build-for verdict (python3 tests/test_swap_classify.py)."""
from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import unittest
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
import swap_classify as sc  # noqa: E402


def paths(*names: str) -> dict:
    return sc.classify_paths(list(names), ROOT)


class PathModeTests(unittest.TestCase):
    def test_docs_and_ci_need_nothing(self):
        got = paths("docs/x.md", ".github/workflows/a.yml", "scripts/ci/x.py", "tests/test_a.py")
        self.assertEqual((got["verdict"], got["tier"], got["classes"], got["swap"]), ("none", "no-rebuild", {}, []))

    def test_ios_only_is_not_the_mac_app(self):
        self.assertEqual(paths("ios/CmuxiOS/App.swift")["tier"], "no-rebuild")

    def test_webviews_swap_the_web_layer(self):
        got = paths("webviews/src/chat/Pane.tsx")
        self.assertEqual((got["verdict"], got["tier"], got["swap"]), ("swap", "swap-only", ["web"]))
        self.assertEqual(got["classes"], {"webviews": ["webviews/src/chat/Pane.tsx"]})

    def test_web_abi_needs_a_build(self):
        got = paths("webviews/src/web-abi.json")
        self.assertEqual((got["verdict"], got["tier"]), ("build", "full-build"))
        self.assertIn("web ABI", got["build"])

    def test_swift_is_a_partial_compile_swap(self):
        got = paths("Sources/Panes/Thing.swift", "webviews/src/a.tsx")
        self.assertEqual((got["verdict"], got["tier"]), ("build", "swap-partial-compile"))
        self.assertEqual(sorted(got["classes"]), ["app_target", "webviews"])

    def test_bundled_resource_and_strings_ride_the_swift_swap(self):
        got = paths("Sources/Resources/theme-files/a.json", "Sources/Localizable.xcstrings")
        self.assertEqual(got["tier"], "swap-partial-compile")
        self.assertEqual(sorted(got["classes"]["resources"]),
                         ["Sources/Localizable.xcstrings", "Sources/Resources/theme-files/a.json"])

    def test_project_plist_entitlements_need_a_full_build(self):
        for path in ("cmux.xcodeproj/project.pbxproj", "Resources/Info.plist", "cmux.entitlements"):
            with self.subTest(path=path):
                self.assertEqual(paths(path)["tier"], "full-build")
        self.assertEqual(paths("cmux.xcodeproj/project.pbxproj")["classes"],
                         {"project": ["cmux.xcodeproj/project.pbxproj"]})

    def test_package_manifest_is_project_and_still_swaps(self):
        got = paths("Packages/macOS/CmuxNext/Package.swift")
        self.assertEqual(got["classes"], {"project": ["Packages/macOS/CmuxNext/Package.swift"]})
        self.assertEqual(got["tier"], "swap-partial-compile")

    def test_daemon_rust_is_the_rust_class(self):
        got = paths("cmux-tui/crates/cmux-cloud-start-core/src/moves/machine_update.rs")
        self.assertEqual(sorted(got["classes"]), ["daemon"])
        self.assertIn(got["tier"], ("swap-only", "full-build"))  # FFI-linked crates need the app: the route says
        if got["tier"] == "swap-only":
            self.assertEqual(got["swap"], ["rust"])

    def test_shape_is_the_findings_docs(self):
        got = paths("webviews/src/a.tsx")
        self.assertEqual(set(got) - {"tier", "classes"}, {"schema", "head", "base", "verdict", "swap", "build", "plan"})
        self.assertEqual(got["schema"], 1)
        self.assertIn(got["verdict"], ("none", "swap", "build"))
        self.assertTrue(set(got["classes"]) <= set(sc.CLASSES))


class EngineAgreementTests(unittest.TestCase):
    """The tier is read from the engine's own plan fields, never from a second rule table."""

    def plan(self, build: dict, layers=()) -> dict:
        return {"needs_build": bool(build), "build": build, "layers": list(layers)}

    def test_tier_follows_swap_carries(self):
        h = sc.engine()
        for build in ({"Swift": ["A.swift"]}, {"strings": ["L.xcstrings"]},
                      {h.HELPERS_REASON: ["cmux-tui/x.rs"]}, {"web ABI": [h.WEB_ABI]},
                      {"unrelated history": ["x"]}):
            with self.subTest(build=build):
                planned = self.plan(build)
                want = "swap-partial-compile" if h.swap_carries(planned) else "full-build"
                self.assertEqual(sc.tier_of(planned), want)

    def test_layers_without_build_is_swap_only(self):
        self.assertEqual(sc.tier_of(self.plan({}, ["web", "rust"])), "swap-only")
        self.assertEqual(sc.tier_of(self.plan({})), "no-rebuild")

    def test_path_classes_follow_live_apply_kinds(self):
        la = sc.live_apply()
        for path, cls in (("webviews/a.tsx", "webviews"), ("cmux-tui/crates/x/src/a.rs", "daemon"),
                          ("docs/a.md", None), ("Sources/A.swift", "app_target"),
                          ("Sources/Base.lproj/L.xcstrings", "resources")):
            with self.subTest(path=path):
                kind = next((r[1] for r in la.PATH_RULES if r[0].search(path)), None)
                self.assertEqual(sc.path_class(path, kind), cls)


@unittest.skipUnless(subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--verify", "-q",
                                     "origin/feat-cmux-next^1"], capture_output=True).returncode == 0,
                     "needs origin/feat-cmux-next")
class CommitModeTests(unittest.TestCase):
    def test_a_merge_against_its_parent(self):
        tip = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "origin/feat-cmux-next"], capture_output=True,
                             text=True).stdout.strip()
        got = sc.classify_commits(ROOT, tip)
        self.assertEqual(got["head"], tip)
        self.assertIn(got["tier"], sc.TIERS)
        self.assertEqual(got["verdict"] == "build", got["plan"]["needs_build"])


class CliTests(unittest.TestCase):
    def test_paths_on_stdin(self):
        old = sys.stdin
        sys.stdin = io.StringIO("webviews/src/a.tsx\ndocs/b.md\n")
        try:
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(sc.main(["--paths", "-"]), 0)
        finally:
            sys.stdin = old
        self.assertEqual(json.loads(out.getvalue())["verdict"], "swap")

    def test_one_mode_only(self):
        with redirect_stdout(io.StringIO()), open(os.devnull, "w") as null:
            err, sys.stderr = sys.stderr, null
            try:
                self.assertEqual(sc.main([]), 2)
            finally:
                sys.stderr = err


if __name__ == "__main__":
    unittest.main()
