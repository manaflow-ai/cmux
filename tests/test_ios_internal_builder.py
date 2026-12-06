#!/usr/bin/env python3
"""Behavior of the cmux-next INTERNAL iOS TestFlight builder's decision logic.

scripts/ci/ios_internal_builder.py decides when a feat-cmux-next head ships to
cmux INTERNAL, stamps the build number, and admits jobs on the dedicated
runner. Design: plans/cmux-next/ios-testflight-builder-DESIGN.md.
"""
from __future__ import annotations

import re
import contextlib
import datetime as dt
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("ios_internal_builder", ROOT / "scripts/ci/ios_internal_builder.py")
ib = importlib.util.module_from_spec(SPEC)
sys.modules["ios_internal_builder"] = ib
SPEC.loader.exec_module(ib)

UTC = dt.timezone.utc
NOW = dt.datetime(2026, 10, 20, 9, 30, 15, tzinfo=UTC)
A = "a" * 40
B = "b" * 40
C = "c" * 40

PACKAGE_SWIFT = """
let package = Package(
    dependencies: [
        .package(path: "../../Packages/Shared/CmuxGhosttyKit"),
        .package(path: "../../Packages/iOS/CmuxTabsKit"),
        .package(path: "../../vendor/stack-auth-swift-sdk-prerelease"),
    ],
    targets: [.binaryTarget(name: "CmuxMobileLinkFFIFFI", path: "Frameworks/CmuxMobileLinkFFI.xcframework")]
)
"""


class CapturedOutput(unittest.TestCase):
    """Holds the builder's stdout and stderr for the test to assert on.

    The builder prints GitHub workflow commands (::error title=cmux INTERNAL builder held::,
    ::warning:: rate-limit retries). This suite runs in the cmux-next checks job, so a fixture's
    line reaching the real stdout showed as a real annotation on a green step.
    """

    def setUp(self):
        super().setUp()
        self.out, self.err = io.StringIO(), io.StringIO()
        for redirect in (contextlib.redirect_stdout(self.out), contextlib.redirect_stderr(self.err)):
            redirect.__enter__()
            self.addCleanup(redirect.__exit__, None, None, None)


def run(sha, conclusion="success", status="completed", minutes_ago=4 * 60, run_id=1):
    created = (NOW - dt.timedelta(minutes=minutes_ago)).isoformat().replace("+00:00", "Z")
    return {"id": run_id, "sha": sha, "status": status, "conclusion": conclusion, "created_at": created}


class BuildNumberTests(unittest.TestCase):
    def test_is_the_utc_timestamp(self):
        self.assertEqual(ib.next_build_number(NOW, None), "20261020093015")

    def test_steps_past_a_newer_or_equal_last_build(self):
        self.assertEqual(ib.next_build_number(NOW, "20261020093015"), "20261020093016")
        self.assertEqual(ib.next_build_number(NOW, "20991231235959"), "20991231235960")

    def test_ignores_an_older_last_build(self):
        self.assertEqual(ib.next_build_number(NOW, "20261019000000"), "20261020093015")

    def test_rejects_a_non_numeric_last_build(self):
        with self.assertRaises(ValueError):
            ib.next_build_number(NOW, "1.2.3")


class MarketingVersionTests(unittest.TestCase):
    def test_reads_project_yml(self):
        text = "settings:\n  base:\n    MARKETING_VERSION: 1.2.0\n    CURRENT_PROJECT_VERSION: 1\n"
        self.assertEqual(ib.marketing_version(text), "1.2.0")

    def test_missing_or_malformed_is_an_error(self):
        with self.assertRaises(ValueError):
            ib.marketing_version("settings: {}\n")
        with self.assertRaises(ValueError):
            ib.marketing_version("    MARKETING_VERSION: $(VERSION)\n")


# The files 42ae21f876a9..9ed01ae57b09 changed under the app's old prefixes or the macOS app: the range of INTERNAL
# build 20261130213252 (run 46517648767), which uploaded and told testers "No app changes since the last build
# (42ae21f876a9)". Leo, 2026-11-30: "why did i get a testflight build with "no new app changes since last update"
# why would it say that if it's true why would it even build".
# The range also moved inline tests out of crates the app links (#70036, "no code change"): those src/*.rs files
# change on disk, not in a release build, so the plan compares them without their #[cfg(test)] modules
# (release_changes; RustReleaseCodeTests below).
NO_APP_CHANGE_RANGE = [
    "Packages/macOS/CmuxNext/Package.swift",
    "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Toast/CmuxToastOverlayHost.swift",
    "Packages/macOS/CmuxNext/app-ffi-pin.json",
    "cmux-next-ios/rust/crates/cmux-mobile-host/tests/host.rs",
    "cmux-tui/crates/acpmux/src/peer.rs",
    "cmux-tui/crates/cmux-design-core/tests/toast.rs",
    "cmux-tui/crates/cmux-rd-proto/src/rd_doc_tests.rs",
    "cmux-tui/crates/cmux-rd-screen/src/stream/paste_tests.rs",
    ".github/workflows/cmux-next-fast-gates.yml",
]
MOVED_TESTS_BEFORE = """use serde::Serialize;

pub fn paste(text: &str) -> String {
    text.replace('\\r', "")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips() {
        assert_eq!(paste("a\\rb {"), "ab {");
    }
}
"""
MOVED_TESTS_AFTER = """use serde::Serialize;

pub fn paste(text: &str) -> String {
    text.replace('\\r', "")
}

#[cfg(test)]
#[path = "paste_tests.rs"]
mod tests;
"""
# A slice of shipped_prefixes() at 9ed01ae57b09: the app, two Swift packages, a plugin input, the FFI's crates.
SHIPPED = (*ib.STATIC_PREFIXES, "cmux-next-ios/CmuxMobileKit/", "Packages/iOS/CmuxTabsKit/",
           "Packages/Shared/CmuxDeviceHub/", "webviews/src/ui/deviceGlyphKinds.json",
           "cmux-next-ios/rust/crates/cmux-mobile-link/", "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/",
           "cmux-tui/crates/cmux-wg/", "cmux-tui/crates/cmux-transport/", "cmux-next-ios/rust/Cargo.lock")


class ShippedPathTests(unittest.TestCase):
    def test_package_paths_come_from_cmux_mobile_kit(self):
        self.assertEqual(
            ib.package_paths(PACKAGE_SWIFT),
            ["Packages/Shared/CmuxGhosttyKit/", "Packages/iOS/CmuxTabsKit/", "vendor/stack-auth-swift-sdk-prerelease/"],
        )

    def test_what_ships_in_the_app(self):
        for path in ("cmux-next-ios/App/RootView.swift", "cmux-next-ios/project.yml", "AppIcon.icon/icon.json",
                     "Packages/iOS/CmuxTabsKit/Sources/X.swift", "Packages/iOS/CmuxTabsKit/Package.swift",
                     "Packages/iOS/CmuxTabsKit/Sources/X/Resources/help.md", "webviews/src/ui/deviceGlyphKinds.json",
                     "cmux-tui/crates/cmux-wg/src/lib.rs", "cmux-next-ios/rust/crates/cmux-mobile-link/src/link.rs",
                     "cmux-next-ios/rust/Cargo.lock", "cmux-next-ios/scripts/testflight-build.sh", ".xcode-version"):
            self.assertTrue(ib.ships(path, SHIPPED), path)

    def test_tests_docs_builder_scripts_and_the_mac_app_do_not_ship(self):
        for path in ("Sources/App/AppDelegate.swift", "cmux-tui/src/cli.rs", "Packages/macOS/CmuxSettings/x.swift",
                     "ios/cmux/Old.swift", "cmux-next-ios/rust/crates/cmux-mobile-host/src/host.rs",
                     "cmux-next-ios/rust/crates/cmux-mobile-link/tests/https_relay.rs",
                     "Packages/iOS/CmuxTabsKit/Tests/CmuxTabsKitTests/T.swift", "cmux-next-ios/UITests/Flow.swift",
                     "cmux-next-ios/verify/plan.md", "cmux-next-ios/FlowSuite/flows.json", "cmux-next-ios/PLAN.md",
                     "cmux-next-ios/scripts/review.sh", "cmux-next-ios/backend/src/link-relay.ts",
                     ".github/workflows/ios-internal-nightly.yml", "scripts/ci/ios_internal_builder.py"):
            self.assertFalse(ib.ships(path, SHIPPED), path)

    def test_the_no_change_build_range_ships_nothing(self):
        self.assertEqual(ib.shipped_changes(NO_APP_CHANGE_RANGE, SHIPPED), [])

    def test_swift_packages_walk_project_yml_and_package_swift(self):
        files = {
            "cmux-next-ios/project.yml": "packages:\n  CmuxMobileKit:\n    path: CmuxMobileKit\n"
                                         "  CmuxConversation:\n    path: ../Packages/iOS/CmuxConversation\n"
                                         "    path: App/Info.plist\n",
            "cmux-next-ios/CmuxMobileKit/Package.swift": PACKAGE_SWIFT,
            "Packages/iOS/CmuxConversation/Package.swift": 'x\n.package(path: "../../Shared/CmuxTheme")\n',
            "Packages/Shared/CmuxTheme/Package.swift": "",
            "Packages/iOS/CmuxTabsKit/Package.swift": "",
            "Packages/Shared/CmuxGhosttyKit/Package.swift": "",
            "vendor/stack-auth-swift-sdk-prerelease/Package.swift": "",
        }
        self.assertEqual(ib.swift_packages(files.get), [
            "Packages/Shared/CmuxGhosttyKit/", "Packages/Shared/CmuxTheme/", "Packages/iOS/CmuxConversation/",
            "Packages/iOS/CmuxTabsKit/", "cmux-next-ios/CmuxMobileKit/", "vendor/stack-auth-swift-sdk-prerelease/"])

    def test_plugin_inputs_are_repo_relative(self):
        plugin = 'let repo = root.appending("../../../")\nlet kinds = repo.appending("webviews/src/ui/k.json")\n'
        self.assertEqual(ib.plugin_inputs("Packages/Shared/CmuxDeviceHub", {"P.swift": plugin}),
                         ["webviews/src/ui/k.json"])


class RustReleaseCodeTests(unittest.TestCase):
    def test_moving_inline_tests_to_a_sibling_changes_no_release_code(self):
        self.assertTrue(ib.only_tests_moved(MOVED_TESTS_BEFORE, MOVED_TESTS_AFTER))

    def test_a_code_change_beside_the_move_is_a_change(self):
        after = MOVED_TESTS_AFTER.replace("text.replace('\\r', \"\")", "text.replace('\\n', \"\")")
        self.assertNotEqual(after, MOVED_TESTS_AFTER)
        self.assertFalse(ib.only_tests_moved(MOVED_TESTS_BEFORE, after))

    def test_a_new_or_deleted_file_is_a_change(self):
        self.assertFalse(ib.only_tests_moved(None, MOVED_TESTS_AFTER))
        self.assertFalse(ib.only_tests_moved(MOVED_TESTS_BEFORE, None))

    def test_only_a_module_closed_at_its_own_indentation_is_stripped(self):
        unclosed = "#[cfg(test)]\nmod tests {\n    fn a() {}\n    }\npub fn real() {}\n"
        self.assertIn("pub fn real", ib.without_test_modules(unclosed))

    def test_unit_test_siblings_never_ship(self):
        for path in ("cmux-tui/crates/cmux-rd-proto/src/rd_doc_tests.rs", "cmux-next-ios/rust/crates/x/src/tests.rs"):
            self.assertFalse(ib.ships(path, ("cmux-tui/", "cmux-next-ios/rust/crates/x/")), path)


class ShippedPrefixesRepoTests(unittest.TestCase):
    """shipped_prefixes() on a real git history: a crate the FFI links ships, a crate beside it does not."""

    def setUp(self):
        if ib._ffi_key_module().tomllib is None:
            self.skipTest("needs Python 3.11+ (tomllib)")
        self.tmp = __import__("tempfile").TemporaryDirectory()
        self.repo = self.tmp.name
        self.git = lambda *a: subprocess.run(["git", "-C", self.repo, *a], check=True, capture_output=True,
                                             text=True).stdout.strip()
        git_fixture_env.init_repo(self.repo)
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")
        files = {
            "cmux-next-ios/project.yml": "packages:\n  CmuxMobileKit:\n    path: CmuxMobileKit\n",
            "cmux-next-ios/CmuxMobileKit/Package.swift": '.package(path: "../../Packages/iOS/CmuxTabsKit"),\n',
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift": "",
            "Packages/iOS/CmuxTabsKit/Package.swift": "",
            "cmux-next-ios/rust/Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n[workspace.dependencies]\n'
                                             'cmux-wg = { path = "../../cmux-tui/crates/cmux-wg" }\n',
            "cmux-next-ios/rust/Cargo.lock": "",
            "cmux-next-ios/rust/scripts/build-xcframework.sh": "",
            "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml":
                '[package]\nname = "f"\n[dependencies]\ncmux-wg.workspace = true\n',
            "cmux-next-ios/rust/crates/cmux-mobile-host/Cargo.toml": '[package]\nname = "h"\n',
            "cmux-tui/Cargo.toml": "[workspace]\n",
            "cmux-tui/rust-toolchain.toml": "",
            "cmux-tui/crates/cmux-wg/Cargo.toml": '[package]\nname = "cmux-wg"\n',
            "cmux-tui/crates/acpmux/Cargo.toml": '[package]\nname = "acpmux"\n',
        }
        for path, text in files.items():
            Path(self.repo, path).parent.mkdir(parents=True, exist_ok=True)
            Path(self.repo, path).write_text(text)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "init")
        self.head = self.git("rev-parse", "HEAD")

    def tearDown(self):
        self.tmp.cleanup()

    def test_the_ffi_closure_ships_and_its_neighbours_do_not(self):
        prefixes = ib.shipped_prefixes(self.repo, self.head)
        self.assertIn("Packages/iOS/CmuxTabsKit/", prefixes)
        for path in ("cmux-tui/crates/cmux-wg/src/lib.rs", "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src/lib.rs",
                     "cmux-next-ios/rust/Cargo.lock", "Packages/iOS/CmuxTabsKit/Sources/A.swift"):
            self.assertTrue(ib.ships(path, prefixes), path)
        for path in ("cmux-tui/crates/acpmux/src/peer.rs", "cmux-next-ios/rust/crates/cmux-mobile-host/src/a.rs",
                     "Packages/macOS/CmuxNext/Sources/A.swift"):
            self.assertFalse(ib.ships(path, prefixes), path)

    def test_release_changes_drop_a_test_move_in_a_linked_crate(self):
        lib = "cmux-tui/crates/cmux-wg/src/lib.rs"
        Path(self.repo, lib).parent.mkdir(parents=True, exist_ok=True)
        Path(self.repo, lib).write_text(MOVED_TESTS_BEFORE)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "inline tests")
        base = self.git("rev-parse", "HEAD")
        Path(self.repo, lib).write_text(MOVED_TESTS_AFTER)
        Path(self.repo, "cmux-tui/crates/cmux-wg/src/paste_tests.rs").write_text("use super::*;\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "move tests (no code change)")
        head = self.git("rev-parse", "HEAD")
        prefixes = ib.shipped_prefixes(self.repo, head)
        changed = ib.changed_files(self.repo, base, head)
        self.assertEqual(ib.shipped_changes(ib.release_changes(self.repo, base, head, changed, prefixes), prefixes), [])
        Path(self.repo, lib).write_text(MOVED_TESTS_AFTER.replace("pub fn paste", "pub fn paste_all"))
        self.git("commit", "-q", "-am", "rename")
        renamed = self.git("rev-parse", "HEAD")
        changed = ib.changed_files(self.repo, base, renamed)
        self.assertEqual(ib.shipped_changes(ib.release_changes(self.repo, base, renamed, changed, prefixes), prefixes),
                         [lib])

    def test_an_unreadable_rust_closure_counts_every_crate(self):
        Path(self.repo, "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml").write_text("not [toml")
        self.git("commit", "-q", "-am", "broken manifest")
        with contextlib.redirect_stderr(io.StringIO()):
            prefixes = ib.shipped_prefixes(self.repo, self.git("rev-parse", "HEAD"))
        self.assertTrue(ib.ships("cmux-tui/crates/acpmux/src/peer.rs", prefixes))


class PlanTests(unittest.TestCase):
    def plan(self, **kw):
        args = dict(head=C, runs=[run(A)], changed=["cmux-next-ios/App/A.swift"], has_cmux_next_ios=True, now=NOW,
                    prefixes=SHIPPED)
        args.update(kw)
        return ib.plan(**args)

    def test_builds_an_ios_change_since_the_last_upload(self):
        decision = self.plan()
        self.assertTrue(decision.build, decision.reason)
        self.assertEqual(decision.base, A)

    def test_first_build_when_nothing_was_uploaded(self):
        decision = self.plan(runs=[], changed=None)
        self.assertTrue(decision.build, decision.reason)
        self.assertIsNone(decision.base)

    def test_skips_until_cmux_next_ios_is_on_the_branch(self):
        decision = self.plan(has_cmux_next_ios=False)
        self.assertFalse(decision.build)
        self.assertIn("cmux-next-ios", decision.reason)

    def test_skips_while_the_signing_branch_predates_the_rename(self):
        decision = self.plan(builder_ready=False)
        self.assertFalse(decision.build)
        self.assertIn("fast-forwards", decision.reason)
        self.assertEqual(decision.base, A)

    def test_skips_the_head_already_uploaded(self):
        decision = self.plan(runs=[run(C)])
        self.assertFalse(decision.build)

    def test_skips_mac_only_changes_while_the_last_upload_is_fresh(self):
        decision = self.plan(changed=["Sources/App/AppDelegate.swift"], runs=[run(A, minutes_ago=60)])
        self.assertFalse(decision.build)

    def test_no_upload_without_an_app_change_however_old_the_last_one(self):
        """Build 20261130213252 (9ed01ae57b09) uploaded with nothing new in the app; a 12 h fallback also uploaded
        any change at all. Neither ships now."""
        for minutes_ago in (60, 12 * 60 + 1, 3 * 24 * 60):
            decision = self.plan(changed=NO_APP_CHANGE_RANGE, runs=[run(A, minutes_ago=minutes_ago)], prefixes=SHIPPED)
            self.assertFalse(decision.build, decision.reason)
            self.assertIn("nothing that ships in the app changed", decision.reason)

    def test_an_app_change_builds_and_names_the_file(self):
        decision = self.plan(changed=[*NO_APP_CHANGE_RANGE, "cmux-next-ios/rust/crates/cmux-mobile-link/src/link.rs"],
                             prefixes=SHIPPED)
        self.assertTrue(decision.build, decision.reason)
        self.assertIn("cmux-mobile-link/src/link.rs", decision.reason)

    def test_unknown_diff_fails_open(self):
        decision = self.plan(changed=None)
        self.assertTrue(decision.build, decision.reason)

    def test_does_not_queue_behind_the_same_head(self):
        decision = self.plan(runs=[run(C, status="queued", conclusion=None, minutes_ago=2, run_id=3), run(A, run_id=2)])
        self.assertFalse(decision.build)

    def test_a_newer_head_replaces_the_pending_one(self):
        # Past the upload gap (a build that has run 3 h): a newer head still queues behind it.
        decision = self.plan(runs=[run(B, status="in_progress", conclusion=None, minutes_ago=3 * 60 + 5, run_id=3), run(A, run_id=2)])
        self.assertTrue(decision.build, decision.reason)

    def test_does_not_replace_a_waiting_submittable_build(self):
        waiting = dict(run(B, status="pending", conclusion=None, minutes_ago=1, run_id=4), submittable=True)
        decision = self.plan(runs=[waiting, run(B, status="in_progress", conclusion=None, minutes_ago=5, run_id=3),
                                   run(A, run_id=2)])
        self.assertFalse(decision.build)
        self.assertIn("submittable build run 4", decision.reason)

    def test_does_not_replace_a_waiting_yolo_build(self):
        waiting = dict(run(B, status="pending", conclusion=None, minutes_ago=1, run_id=4), yolo=True)
        decision = self.plan(runs=[waiting, run(A, status="in_progress", conclusion=None, minutes_ago=5 * 60, run_id=3),
                                   run(A, minutes_ago=6 * 60, run_id=2)])
        self.assertFalse(decision.build)
        self.assertIn("YOLO build run 4", decision.reason)

    def test_a_yolo_upload_is_never_the_nightly_base(self):
        decision = self.plan(runs=[dict(run(B, minutes_ago=4 * 60, run_id=3), yolo=True),
                                   run(A, minutes_ago=8 * 60, run_id=2)])
        self.assertTrue(decision.build, decision.reason)
        self.assertEqual(decision.base, A)

    def test_a_yolo_upload_counts_for_the_upload_gap(self):
        decision = self.plan(runs=[dict(run(B, minutes_ago=10, run_id=3), yolo=True),
                                   run(A, minutes_ago=8 * 60, run_id=2)])
        self.assertFalse(decision.build)
        self.assertIn("run 3", decision.reason)

    def test_failed_yolo_builds_do_not_back_off_the_nightly(self):
        failures = [dict(run(B, conclusion="failure", minutes_ago=10 + i, run_id=10 - i), yolo=True) for i in range(3)]
        decision = self.plan(runs=[*failures, run(A, minutes_ago=8 * 60, run_id=2)])
        self.assertTrue(decision.build, decision.reason)
        self.assertEqual(decision.base, A)

    def test_marks_runs_whose_sha_is_a_yolo_stack(self):
        runs = ib.mark_yolo([{"sha": A}, {"sha": B}], {B})
        self.assertEqual([r["yolo"] for r in runs], [False, True])

    def test_reads_yolo_stack_tips(self):
        refs = json.dumps([{"ref": "refs/heads/ios-yolo/20261123T1030Z-1", "object": {"sha": B, "type": "commit"}}])
        self.assertEqual(ib.yolo_shas(runner=FakeGh((0, refs, "")), sleep=lambda _s: None), {B})
        self.assertEqual(ib.yolo_shas(runner=FakeGh((1, "", "gh: Not Found (HTTP 404)")), sleep=lambda _s: None),
                         set())

    def test_a_running_submittable_build_does_not_hold_the_next_head(self):
        running = dict(run(B, status="in_progress", conclusion=None, minutes_ago=3 * 60 + 5, run_id=3), submittable=True)
        decision = self.plan(runs=[running, run(A, run_id=2)])
        self.assertTrue(decision.build, decision.reason)

    def test_does_not_retry_a_failed_head(self):
        decision = self.plan(runs=[run(C, conclusion="failure", minutes_ago=30, run_id=3), run(A, run_id=2)])
        self.assertFalse(decision.build)

    def test_retries_a_failed_head_after_the_fallback_interval(self):
        decision = self.plan(runs=[run(C, conclusion="failure", minutes_ago=12 * 60 + 1, run_id=3),
                                   run(A, minutes_ago=13 * 60, run_id=2)])
        self.assertTrue(decision.build, decision.reason)

    def test_cancelled_runs_do_not_count(self):
        decision = self.plan(runs=[run(C, conclusion="cancelled", minutes_ago=30, run_id=3), run(A, run_id=2)])
        self.assertTrue(decision.build, decision.reason)

    def test_one_upload_per_gap(self):
        """2026-11-22: eight cmux INTERNAL uploads in five hours, one App Store Connect email each."""
        recent = self.plan(runs=[run(A, minutes_ago=10, run_id=2)])
        self.assertFalse(recent.build)
        self.assertIn("next upload waits until", recent.reason)
        in_flight = self.plan(runs=[run(B, status="in_progress", conclusion=None, minutes_ago=5, run_id=3), run(A, run_id=2)])
        self.assertFalse(in_flight.build)
        self.assertTrue(self.plan(runs=[run(A, minutes_ago=15, run_id=2)]).build)
        # A person's dispatch skips the gap.
        self.assertTrue(self.plan(runs=[run(A, minutes_ago=60, run_id=2)], force=True).build)
        # A failure does not start the gap.
        self.assertTrue(self.plan(runs=[run(B, conclusion="failure", minutes_ago=30, run_id=3), run(A, run_id=2)]).build)

    def test_a_head_merged_during_a_build_queues_behind_it_not_hours_later(self):
        """2026-11-25: the 3 h gap held the next head until 22:04Z after 8c8416506ba1 built at 19:04Z (uploaded
        20:09Z); Leo: "Why are these iPhone builds still so slow and unverified?" A build past the gap lets the next
        iOS head dispatch, so it waits in the concurrency group and starts as the running one ends."""
        running = run(B, status="in_progress", conclusion=None, minutes_ago=35, run_id=3)
        decision = self.plan(runs=[running, run(A, minutes_ago=4 * 60, run_id=2)])
        self.assertTrue(decision.build, decision.reason)
        self.assertLess(ib.MIN_UPLOAD_GAP, dt.timedelta(hours=1))
        # Under one build (17 to 22 min), so the gap never delays a head past the running build's end.
        self.assertLessEqual(ib.MIN_UPLOAD_GAP, dt.timedelta(minutes=17))

    def test_base_is_the_newest_success(self):
        decision = self.plan(runs=[run(B, conclusion="failure", run_id=3), run(A, minutes_ago=120, run_id=2)])
        self.assertEqual(decision.base, A)


def failing(n, newest_minutes_ago=10, ok_minutes_ago=24 * 60):
    """n failed builds of distinct heads, 25 minutes apart (newest first), then the last upload of A."""
    shas = [f"{i:040x}" for i in range(1, n + 1)]
    return ([run(s, conclusion="failure", minutes_ago=newest_minutes_ago + 25 * i, run_id=100 - i)
             for i, s in enumerate(shas)] + [run(A, minutes_ago=ok_minutes_ago, run_id=1)])


class FailureBackoffTests(unittest.TestCase):
    """cmuxterm-hq#5424: the builder built every new head while each failed the same way (58 in a row, 23.2 Mac h/day)."""

    plan = PlanTests.plan

    IOS = ["cmux-next-ios/App/A.swift"]

    def test_one_failure_still_builds_the_next_head(self):
        decision = self.plan(runs=failing(1), since_failure=self.IOS)
        self.assertTrue(decision.build, decision.reason)

    def test_repeated_failures_back_off_even_on_a_new_ios_head(self):
        decision = self.plan(runs=failing(2, newest_minutes_ago=10), since_failure=self.IOS)
        self.assertFalse(decision.build)
        self.assertIn("2 builds failed in a row", decision.reason)
        self.assertTrue(self.plan(runs=failing(2, newest_minutes_ago=31), since_failure=self.IOS).build)

    def test_backoff_doubles_up_to_six_hours(self):
        self.assertEqual(ib.failure_backoff(1), dt.timedelta(0))
        self.assertEqual(ib.failure_backoff(2), dt.timedelta(minutes=30))
        self.assertEqual(ib.failure_backoff(4), dt.timedelta(hours=2))
        self.assertEqual(ib.failure_backoff(58), dt.timedelta(hours=6))
        self.assertFalse(self.plan(runs=failing(20, newest_minutes_ago=5 * 60), since_failure=self.IOS).build)
        self.assertTrue(self.plan(runs=failing(20, newest_minutes_ago=6 * 60 + 1), since_failure=self.IOS).build)

    def test_same_input_as_the_failure_waits_six_hours_even_after_one_failure(self):
        decision = self.plan(runs=failing(1, newest_minutes_ago=60), since_failure=["Sources/App/AppDelegate.swift"])
        self.assertFalse(decision.build)
        self.assertIn("nothing the app builds from changed", decision.reason)
        self.assertTrue(self.plan(runs=failing(1, newest_minutes_ago=6 * 60 + 1),
                                  since_failure=["Sources/App/AppDelegate.swift"]).build)

    def test_unknown_change_since_the_failure_uses_the_backoff_only(self):
        self.assertTrue(self.plan(runs=failing(1, newest_minutes_ago=60), since_failure=None).build)

    def test_no_dispatch_behind_a_running_build_while_failing(self):
        runs = [run(B, status="in_progress", conclusion=None, minutes_ago=5, run_id=200)] + failing(1, 30)
        decision = self.plan(runs=runs, since_failure=self.IOS)
        self.assertFalse(decision.build)
        self.assertIn("still running", decision.reason)
        # healthy builder: a newer head still replaces the waiting one (unchanged)
        self.assertTrue(self.plan(runs=[run(B, status="in_progress", conclusion=None, minutes_ago=3 * 60 + 5, run_id=3),
                                        run(A, run_id=2)]).build)

    def test_a_success_resets_the_backoff(self):
        runs = [run(B, minutes_ago=3 * 60 + 5, run_id=300)] + failing(10, newest_minutes_ago=4 * 60)
        self.assertTrue(self.plan(runs=runs, since_failure=None).build)

    def test_cancelled_runs_neither_count_nor_reset(self):
        runs = [run(B, conclusion="cancelled", minutes_ago=1, run_id=300)] + failing(3, newest_minutes_ago=10)
        self.assertFalse(self.plan(runs=runs, since_failure=self.IOS).build)

    def test_a_person_can_force_past_the_backoff(self):
        self.assertTrue(self.plan(runs=failing(10, newest_minutes_ago=10), since_failure=self.IOS, force=True).build)

    def test_a_moved_builder_ends_the_backoff_once(self):
        """2026-11-18: five uploads failed at signing on rc/cnx-ios-builder da0918c6; #45734 moved it to 14fd5713,
        and the backoff still held f6120f8 (the keyboard fix) for up to 6 h because only iOS changes counted."""
        old, new = "d" * 40, "e" * 40
        runs = [dict(r, builder=old) for r in failing(5, newest_minutes_ago=10)]
        held = self.plan(runs=runs, since_failure=["Sources/App/AppDelegate.swift"], builder_sha=old)
        self.assertFalse(held.build)
        decision = self.plan(runs=runs, since_failure=["Sources/App/AppDelegate.swift"], builder_sha=new)
        self.assertTrue(decision.build, decision.reason)
        # The head that failed on the old builder is retried on the new one.
        self.assertTrue(self.plan(runs=runs, head=runs[0]["sha"], since_failure=[], builder_sha=new).build)
        # Still never behind a running build, and a failure on the new builder backs off again.
        running = [run(B, status="in_progress", conclusion=None, minutes_ago=5, run_id=300)] + runs
        self.assertFalse(self.plan(runs=running, since_failure=self.IOS, builder_sha=new).build)
        again = [dict(run(B, conclusion="failure", minutes_ago=5, run_id=300), builder=new)] + runs
        self.assertFalse(self.plan(runs=again, since_failure=self.IOS, builder_sha=new).build)
        # An unknown tip or run builder keeps today's backoff.
        self.assertFalse(self.plan(runs=runs, since_failure=self.IOS, builder_sha=None).build)
        self.assertFalse(self.plan(runs=failing(5, newest_minutes_ago=10), since_failure=self.IOS,
                                   builder_sha=new).build)

    def test_no_upload_in_the_run_window_still_backs_off(self):
        """58 failures push the last success off the 50-run page; that is not "no upload yet"."""
        runs = failing(50)[:-1]
        self.assertFalse(self.plan(runs=runs, since_failure=self.IOS).build)


class StallAlarmTests(unittest.TestCase):
    """2026-12-03: seven INTERNAL builds failed in a row for 15 hours behind green decide runs; nobody saw it."""

    def test_two_failures_stay_quiet(self):
        self.assertIsNone(ib.stall_alarm(failing(2)))

    def test_three_failures_in_a_row_raise_the_alarm(self):
        alarm = ib.stall_alarm(failing(3))
        self.assertIsNotNone(alarm)
        self.assertIn("3 builds failed in a row", alarm)
        self.assertIn("actions/runs/100", alarm)
        self.assertIn("since run 1", alarm)

    def test_a_success_clears_it(self):
        runs = [run(B, minutes_ago=5, run_id=200)] + failing(5)
        self.assertIsNone(ib.stall_alarm(runs))

    def test_yolo_and_cancelled_runs_do_not_count(self):
        runs = failing(2)
        runs.insert(0, dict(run(C, conclusion="failure", minutes_ago=1, run_id=300), yolo=True))
        runs.insert(0, run(C, conclusion="cancelled", minutes_ago=0, run_id=301))
        self.assertIsNone(ib.stall_alarm(runs))

    def test_the_output_and_annotation(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            import tempfile
            with tempfile.NamedTemporaryFile("r", suffix=".out") as out:
                os.environ["GITHUB_OUTPUT"] = out.name
                os.environ.pop("GITHUB_STEP_SUMMARY", None)
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    ib._write_stall("cmux INTERNAL is not shipping: x")
                    ib._write_stall(None)
                self.assertEqual(out.read(), "stalled=true\nstalled=false\n")
                self.assertIn("::error title=cmux INTERNAL stalled::", buf.getvalue())

    def test_the_trigger_fails_on_it(self):
        workflow = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()
        self.assertIn("if: steps.plan.outputs.stalled == 'true'", workflow)


class BuilderScriptProbeTests(unittest.TestCase):
    """builder_has_script reads the signing branch with git; the contents API is only the fallback."""

    def git(self, *args, cwd):
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=cwd, check=True,
                       capture_output=True)

    def repos(self, root: Path, *, with_script: bool, with_branch: bool = True) -> Path:
        origin, work = root / "origin.git", root / "work"
        git_fixture_env.init_repo(origin, "--bare", cwd=root)
        self.git("init", "-q", "-b", "feat-cmux-next", str(work), cwd=root)
        (work / "README").write_text("x")
        self.git("add", "README", cwd=work)
        self.git("commit", "-q", "-m", "base", cwd=work)
        self.git("remote", "add", "origin", str(origin), cwd=work)
        self.git("push", "-q", "origin", "feat-cmux-next", cwd=work)
        if with_branch:
            self.git("checkout", "-q", "-b", "builder", cwd=work)
            if with_script:
                script = work / ib.BUILDER_SCRIPT
                script.parent.mkdir(parents=True)
                script.write_text("#!/bin/sh\n")
                self.git("add", ib.BUILDER_SCRIPT, cwd=work)
            self.git("commit", "-q", "--allow-empty", "-m", "builder", cwd=work)
            self.git("push", "-q", "origin", f"builder:{ib.BUILDER_REF}", cwd=work)
            self.git("checkout", "-q", "feat-cmux-next", cwd=work)
        clone = root / "clone"
        # The decide job's checkout: one branch, depth 1, blobless; the probe's fetch then takes --depth=1 too.
        self.git("clone", "-q", "--depth=1", "--filter=blob:none", "-b", "feat-cmux-next", f"file://{origin}",
                 str(clone), cwd=root)
        shallow = subprocess.run(["git", "-C", str(clone), "rev-parse", "--is-shallow-repository"],
                                 capture_output=True, text=True, check=True).stdout.strip()
        self.assertEqual(shallow, "true")
        return clone

    def probe(self, clone: Path, gh_answer: subprocess.CompletedProcess | None = None):
        real_run = subprocess.run
        api_calls = []

        def run(args, *a, **kw):
            if args and args[0] == "gh":
                api_calls.append(args)
                return gh_answer
            return real_run(args, *a, **kw)

        with mock.patch.object(ib.subprocess, "run", side_effect=run), \
                mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "manaflow-ai/cmux"}):
            answer = ib.builder_has_script(str(clone))
        return answer, api_calls

    def test_present_script_is_read_with_git_and_no_api_call(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            clone = self.repos(Path(directory), with_script=True)
            self.assertIsNone(ib.builder_tip(str(clone)))
            answer, api_calls = self.probe(clone)
            # The probe's fetch also gives the plan the builder's tip (no REST call).
            tip = subprocess.run(["git", "-C", str(Path(directory) / "origin.git"), "rev-parse", ib.BUILDER_REF],
                                 capture_output=True, text=True, check=True).stdout.strip()
            self.assertEqual(ib.builder_tip(str(clone)), tip)
        self.assertTrue(answer)
        self.assertEqual(api_calls, [])

    def test_missing_script_is_read_with_git_and_no_api_call(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            answer, api_calls = self.probe(self.repos(Path(directory), with_script=False))
        self.assertFalse(answer)
        self.assertEqual(api_calls, [])

    def test_unfetchable_branch_falls_back_to_the_contents_api(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            clone = self.repos(Path(directory), with_script=True, with_branch=False)
            found = subprocess.CompletedProcess(["gh"], 0, ib.BUILDER_SCRIPT + "\n", "")
            answer, api_calls = self.probe(clone, found)
            self.assertTrue(answer)
            self.assertEqual(len(api_calls), 1)
            self.assertIn(f"repos/manaflow-ai/cmux/contents/{ib.BUILDER_SCRIPT}", api_calls[0])
            missing = subprocess.CompletedProcess(["gh"], 1, "", "gh: Not Found (HTTP 404)")
            self.assertFalse(self.probe(clone, missing)[0])
            down = subprocess.CompletedProcess(["gh"], 1, "", "HTTP 502")
            self.assertTrue(self.probe(clone, down)[0])


class AdmitTests(unittest.TestCase):
    def env(self, **kw):
        env = {
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/ios-internal-nightly.yml@refs/heads/rc/cnx-ios-builder",
            "GITHUB_JOB": "archive",
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REF": "refs/heads/rc/cnx-ios-builder",
        }
        env.update(kw)
        return env

    def test_admits_the_archive_job(self):
        ok, reason = ib.admit(self.env(), 100 * 1024 ** 3)
        self.assertTrue(ok, reason)

    def test_refuses_everything_else(self):
        for change in ({"GITHUB_REPOSITORY": "someone/fork"},
                       {"GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/nightly-next"},
                       {"GITHUB_JOB": "upload"},
                       {"GITHUB_EVENT_NAME": "pull_request"},
                       {"GITHUB_REF": "refs/heads/feat-cmux-next"}):
            ok, _ = ib.admit(self.env(**change), 100 * 1024 ** 3)
            self.assertFalse(ok, change)

    def test_admits_the_cmux_testflight_twins_archive(self):
        """The twin's archive takes cmux INTERNAL's runs-on, the dedicated minis included."""
        ok, reason = ib.admit(self.env(GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/ios-cmux-testflight.yml"
                                                         "@refs/heads/rc/cnx-ios-builder"), 100 * 1024 ** 3)
        self.assertTrue(ok, reason)
        self.assertIn("cmux TestFlight", reason)
        ok, _ = ib.admit(self.env(GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/ios-cmux-testflight.yml"
                                                     "@refs/heads/rc/cnx-ios-builder", GITHUB_JOB="upload"), 100 * 1024 ** 3)
        self.assertFalse(ok)

    def test_refuses_on_low_disk(self):
        ok, reason = ib.admit(self.env(), 10 * 1024 ** 3)
        self.assertFalse(ok)
        self.assertIn("GiB", reason)


class PruneTests(CapturedOutput):
    """cmux23 fell to 39.9 GiB free on 2026-10-22 (run 39731717858) and refused every archive job."""

    def setUp(self):
        super().setUp()
        import tempfile
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(__import__("shutil").rmtree, self.tmp, True)
        self.root = self.tmp / "cmux-mobile-builds"
        self.legacy = self.tmp / "cnx-ios-builds"
        for name, value in (("BUILDS_ROOT", self.root), ("LEGACY_ROOTS", (self.legacy,)),
                            ("RUNNER_DIR", self.tmp / "runner")):
            patcher = mock.patch.object(ib, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def make(self, rel, age_s=0, now=1_000_000.0):
        path = self.root / rel
        path.mkdir(parents=True, exist_ok=True)
        os.utime(path, (now - age_s, now - age_s))
        return path

    def test_keeps_only_the_newest_build_folders(self):
        for i in range(ib.KEEP_OUTPUTS + 2):
            self.make(f"2026102{i}-abc-testflight", age_s=3600 * (10 - i))
        cache = self.make(".cache/spm")
        ib._prune(1_000_000.0)
        left = sorted(p.name for p in self.root.iterdir() if not p.name.startswith("."))
        self.assertEqual(len(left), ib.KEEP_OUTPUTS)
        self.assertNotIn("20261020-abc-testflight", left)
        self.assertTrue(cache.is_dir())

    def test_pressure_trim_removes_legacy_root_work_old_xcframeworks_and_cargo_target(self):
        (self.legacy / ".cache").mkdir(parents=True)
        self.make(".work/20261021-dead-testflight/dd")
        for i in range(ib.KEEP_XCFRAMEWORKS + 2):
            self.make(f".cache/xcframework/key{i}", age_s=100 * (10 - i))
        self.make(".cache/cmux-mobile-rust-target/release")
        spm = self.make(".cache/spm/checkouts")
        output = self.make("20261022-abc-testflight")
        ib.prune_caches()
        self.assertFalse(self.legacy.exists())
        self.assertEqual(list((self.root / ".work").iterdir()), [])
        keys = sorted(p.name for p in (self.root / ".cache/xcframework").iterdir())
        self.assertEqual(keys, [f"key{i}" for i in range(2, ib.KEEP_XCFRAMEWORKS + 2)])
        self.assertFalse((self.root / ".cache/cmux-mobile-rust-target").exists())
        self.assertTrue(spm.is_dir())
        self.assertTrue(output.is_dir())

    def test_tick_trims_caches_only_when_low_and_idle(self):
        usage = lambda free: mock.Mock(free=free)
        with mock.patch.object(ib, "STATE_DIR", self.tmp / "state"), \
                mock.patch.object(ib, "LOG_PATH", self.tmp / "log"), \
                mock.patch.object(ib, "_public_runs", return_value=[]), \
                mock.patch.object(ib.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")), \
                mock.patch.object(ib, "prune_caches", return_value=0) as trim:
            for free, busy, expect in ((100 * 1024 ** 3, False, 0), (39 * 1024 ** 3, True, 0),
                                       (39 * 1024 ** 3, False, 1)):
                trim.reset_mock()
                with mock.patch.object(ib.shutil, "disk_usage", return_value=usage(free)), \
                        mock.patch.object(ib, "job_running", return_value=busy):
                    ib.tick()
                self.assertEqual(trim.call_count, expect, (free, busy))

    def test_admit_trims_and_rechecks_when_only_disk_refuses(self):
        env = AdmitTests.env(None)
        frees = iter([39 * 1024 ** 3, 80 * 1024 ** 3])
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(ib, "LOG_PATH", self.tmp / "log"), \
                mock.patch.object(ib.shutil, "disk_usage", side_effect=lambda _p: mock.Mock(free=next(frees))), \
                mock.patch.object(ib, "prune_caches", return_value=3) as trim:
            self.assertEqual(ib.main(["admit"]), 0)
        trim.assert_called_once()
        self.assertIn("ios-internal-builder: admitted", self.out.getvalue())

    def test_admit_does_not_trim_for_a_refused_job(self):
        env = AdmitTests.env(None, GITHUB_JOB="upload")
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(ib, "LOG_PATH", self.tmp / "log"), \
                mock.patch.object(ib.shutil, "disk_usage", return_value=mock.Mock(free=10 * 1024 ** 3)), \
                mock.patch.object(ib, "prune_caches") as trim:
            self.assertEqual(ib.main(["admit"]), 1)
        trim.assert_not_called()
        self.assertIn("ios-internal-builder: job upload is not archive", self.err.getvalue())


    def test_newest_cap_counts_only_testflight_folders(self):
        other = self.make("20261001-abc-prod", age_s=3600)
        for i in range(ib.KEEP_OUTPUTS + 1):
            self.make(f"2026102{i}-abc-testflight", age_s=60 * (10 - i))
        ib._prune(1_000_000.0)
        self.assertTrue(other.is_dir())
        self.assertFalse((self.root / "20261020-abc-testflight").exists())

    def test_pressure_trim_leaves_a_symlinked_cargo_target_and_empties_trash(self):
        real = self.tmp / "elsewhere"
        real.mkdir()
        (self.root / ".cache").mkdir(parents=True)
        (self.root / ".cache/cmux-mobile-rust-target").symlink_to(real)
        ib.prune_caches()
        self.assertTrue(real.is_dir())
        self.make(".trash/leftover")
        ib._prune(1_000_000.0)
        self.assertEqual(list((self.root / ".trash").iterdir()), [])

    def test_job_running_matches_a_worker_from_any_runner_bin(self):
        seen = []

        def pgrep(argv, **_kw):
            seen.append(argv[-1])
            return subprocess.CompletedProcess(argv, 0 if argv[-1] == "Runner.Worker" else 1, "", "")
        with mock.patch.object(ib.subprocess, "run", side_effect=pgrep):
            self.assertTrue(ib.job_running())
        self.assertEqual(seen, ["Runner.Worker"])
        with mock.patch.object(ib.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "")):
            self.assertFalse(ib.job_running())

    def test_admit_refuses_cleanly_when_the_trim_fails_or_frees_too_little(self):
        env = AdmitTests.env(None)
        for effect in (PermissionError("denied"), None):
            with mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch.object(ib, "LOG_PATH", self.tmp / "log"), \
                    mock.patch.object(ib.shutil, "disk_usage", return_value=mock.Mock(free=39 * 1024 ** 3)), \
                    mock.patch.object(ib, "prune_caches", side_effect=effect):
                self.assertEqual(ib.main(["admit"]), 1)
        self.assertEqual(self.err.getvalue().count("below 40 GiB"), 2, self.err.getvalue())


class FakeGh:
    """Stands in for subprocess.run(["gh", "api", ...]): answers from a script of (returncode, stdout, stderr)."""

    def __init__(self, *answers):
        self.answers = list(answers)
        self.calls = 0

    def __call__(self, argv, **_kw):
        self.calls += 1
        code, out, err = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        return subprocess.CompletedProcess(argv, code, out, err)


RATE_LIMITED = (1, "", "gh: API rate limit exceeded for installation ID 1234. (HTTP 403)")
RUNS_JSON = json.dumps({"workflow_runs": [{"id": 7, "display_title": f"cmux-next-ios INTERNAL {A}",
                                           "status": "completed", "conclusion": "success",
                                           "created_at": "2026-10-20T08:00:00Z", "head_sha": "f" * 40}]})


class FakeClock:
    """time.time and time.sleep for a test: sleeping moves the clock, nothing really waits."""

    def __init__(self):
        self.start = self.now = 1_800_000_000.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class RoutedGh:
    """FakeGh that answers `gh api rate_limit` (free, never rate-limited) apart from the scripted calls."""

    def __init__(self, *answers, reset_in=None, clock=None):
        self.answers, self.reset_in, self.clock = list(answers), reset_in, clock
        self.reads = self.rate_limit_reads = 0
        self.argvs = []

    def __call__(self, argv, **_kw):
        if argv[:3] == ["gh", "api", "rate_limit"]:
            self.rate_limit_reads += 1
            if self.reset_in is None:
                return subprocess.CompletedProcess(argv, 0, json.dumps(
                    {"resources": {"core": {"remaining": 4000, "reset": 0}}}), "")
            return subprocess.CompletedProcess(argv, 0, json.dumps(
                {"resources": {"core": {"remaining": 0, "reset": self.clock() + self.reset_in}}}), "")
        self.reads += 1
        self.argvs.append(argv)
        code, out, err = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        return subprocess.CompletedProcess(argv, code, out, err)


class GitHubApiTests(CapturedOutput):
    """Run 39724971722: a rate-limited `gh api` read turned the whole decide job red."""

    def test_retries_a_rate_limited_read(self):
        gh = FakeGh(RATE_LIMITED, (0, RUNS_JSON, ""))
        runs = ib.builder_runs(runner=gh, sleep=lambda _s: None)
        self.assertEqual([r["sha"] for r in runs], [A])
        self.assertEqual(runs[0]["builder"], "f" * 40)
        self.assertFalse(runs[0]["submittable"])
        self.assertEqual(gh.calls, 2)
        self.assertIn("::warning::gh api repos/manaflow-ai/cmux/actions/workflows/ios-internal-nightly.yml/runs",
                      self.err.getvalue())
        self.assertIn("(HTTP 403); retry 1/3 in 10s", self.err.getvalue())

    def test_reads_a_submittable_run_from_its_title(self):
        runs_json = json.dumps({"workflow_runs": [{"id": 8, "display_title": f"cmux-next-ios INTERNAL {A} (submittable)",
                                                   "status": "pending", "conclusion": None,
                                                   "created_at": "2026-10-20T08:00:00Z", "head_sha": "f" * 40}]})
        runs = ib.builder_runs(runner=FakeGh((0, runs_json, "")), sleep=lambda _s: None)
        self.assertTrue(runs[0]["submittable"])

    def _failed_run_with_jobs(self, jobs):
        runs_json = json.dumps({"workflow_runs": [{"id": 46081613482, "display_title": f"cmux-next-ios INTERNAL {A}",
                                                   "status": "completed", "conclusion": "failure",
                                                   "created_at": "2026-10-20T08:00:00Z", "head_sha": "f" * 40}]})
        gh = FakeGh((0, runs_json, ""), (0, json.dumps({"jobs": jobs}), ""))
        return ib.builder_runs(runner=gh, sleep=lambda _s: None), gh

    def test_an_archive_that_never_got_a_runner_is_no_attempt(self):
        """Run 46081613482: the archive was cancelled with no runner ("not acquired by Runner of type self-hosted"),
        the run concluded failure, and the plan held every INTERNAL build for 6 h (decide run 46083735879)."""
        runs, gh = self._failed_run_with_jobs([
            {"name": "Pick the archive runner", "conclusion": "success", "runner_name": "pool-1"},
            {"name": "Archive (unsigned, no secrets)", "conclusion": "cancelled", "runner_name": ""},
            {"name": "Sign, validate, upload to cmux INTERNAL", "conclusion": "skipped", "runner_name": None}])
        self.assertEqual(gh.calls, 2)
        self.assertEqual(runs[0]["conclusion"], "cancelled")
        later = NOW + dt.timedelta(minutes=10)
        runs[0]["created_at"] = (NOW - dt.timedelta(minutes=5)).strftime("%Y-%m-%dT%H:%M:%SZ")
        decision = ib.plan(B, ib.mark_yolo(runs, set()), [], True, later, ib.STATIC_PREFIXES,
                           since_failure=["docs/x.md"])
        self.assertFalse(decision.reason.startswith("BLOCKED"), decision.reason)

    def test_an_archive_that_failed_on_a_runner_stays_a_failure(self):
        runs, _ = self._failed_run_with_jobs([
            {"name": "Archive (unsigned, no secrets)", "conclusion": "failure", "runner_name": "cmux23-glaeda-7"}])
        self.assertEqual(runs[0]["conclusion"], "failure")
        runs, _ = self._failed_run_with_jobs([
            {"name": "Archive (unsigned, no secrets)", "conclusion": "cancelled", "runner_name": "cmux23-glaeda-7"}])
        self.assertEqual(runs[0]["conclusion"], "failure")

    def test_unreadable_jobs_keep_the_failure(self):
        runs_json = json.dumps({"workflow_runs": [{"id": 9, "display_title": f"cmux-next-ios INTERNAL {A}",
                                                   "status": "completed", "conclusion": "failure",
                                                   "created_at": "2026-10-20T08:00:00Z", "head_sha": "f" * 40}]})
        gh = FakeGh((0, runs_json, ""), (1, "", "gh: Not Found (HTTP 404)"))
        self.assertEqual(ib.builder_runs(runner=gh, sleep=lambda _s: None)[0]["conclusion"], "failure")

    def test_unregistered_workflow_is_no_runs(self):
        gh = FakeGh((1, "", "gh: Not Found (HTTP 404)"))
        self.assertEqual(ib.builder_runs(runner=gh, sleep=lambda _s: None), [])
        self.assertEqual(gh.calls, 1)

    def test_lasting_outage_builds_the_head_instead_of_dropping_it(self):
        """2026-11-25, trigger run 45707227721: the plan skipped on a spent installation limit, the next push met
        the same limit, and no INTERNAL build ran from 19:04Z to 21:47Z. Past the whole wait it fails open."""
        clock = FakeClock()
        gh = RoutedGh(RATE_LIMITED, reset_in=None, clock=clock)
        out = self.output_file()
        with mock.patch.object(ib, "_show", return_value="x"), \
                mock.patch.object(ib, "builder_has_script", return_value=True), \
                mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
            code = ib.cmd_plan(A, ".", runner=gh, sleep=clock.sleep, clock=clock)
        self.assertEqual(code, 0)
        self.assertIn("build=true", out.read_text())
        self.assertIn("base=\n", out.read_text())
        self.assertIn("BUILD: the builder's run list stayed unreadable", self.out.getvalue())
        self.assertNotIn("skip: GitHub API rate-limited or down", self.out.getvalue())
        # It waited the whole budget, in steps, before failing open.
        self.assertGreaterEqual(clock.now - clock.start, ib.PLAN_API_WAIT.total_seconds())
        self.assertGreater(gh.reads, 4)

    def test_a_spent_limit_waits_for_its_reset_then_plans(self):
        clock = FakeClock()
        # Four rate-limited tries (one _gh_json round), then the limit resets and the run list reads.
        gh = RoutedGh(RATE_LIMITED, RATE_LIMITED, RATE_LIMITED, RATE_LIMITED, (0, RUNS_JSON, ""),
                      reset_in=600, clock=clock)
        out = self.output_file()
        with mock.patch.object(ib, "_show", return_value="x"), \
                mock.patch.object(ib, "builder_has_script", return_value=True), \
                mock.patch.object(ib, "builder_tip", return_value=None), \
                mock.patch.object(ib, "yolo_shas", return_value=set()), \
                mock.patch.object(ib, "changed_files", return_value=["cmux-next-ios/App.swift"]), \
                mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
            code = ib.cmd_plan(B, ".", runner=gh, sleep=clock.sleep, clock=clock)
        self.assertEqual(code, 0)
        self.assertIn("build=true", out.read_text())
        self.assertIn(f"base={A}", out.read_text())  # planned from the real run list, not failed open
        self.assertIn("trying again in 605s", self.out.getvalue())
        self.assertEqual(gh.rate_limit_reads, 1)

    def test_an_outage_never_builds_before_cmux_next_ios_lands(self):
        clock = FakeClock()
        out = self.output_file()
        with mock.patch.object(ib, "_show", return_value=None), mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
            ib.cmd_plan(A, ".", runner=RoutedGh(RATE_LIMITED, clock=clock), sleep=clock.sleep, clock=clock)
        self.assertIn("build=false", out.read_text())

    def test_dispatch_waits_out_a_spent_limit(self):
        clock = FakeClock()
        gh = RoutedGh(RATE_LIMITED, RATE_LIMITED, RATE_LIMITED, RATE_LIMITED, (0, "", ""), reset_in=120, clock=clock)
        self.assertEqual(ib.cmd_dispatch(A, B, runner=gh, sleep=clock.sleep, clock=clock), 0)
        post = gh.argvs[-1]
        self.assertEqual(post[:5], ["gh", "api", "-X", "POST",
                                    "repos/manaflow-ai/cmux/actions/workflows/ios-internal-nightly.yml/dispatches"])
        self.assertIn("ref=rc/cnx-ios-builder", post)
        self.assertIn(f"inputs[sha]={A}", post)
        self.assertIn(f"inputs[base]={B}", post)
        self.assertIn(f"dispatched cmux-next-ios INTERNAL {A} (base {B})", self.out.getvalue())

    def test_submittable_dispatch_asks_the_builder_for_an_app_review_build(self):
        clock = FakeClock()
        gh = RoutedGh((0, "", ""), clock=clock)
        self.assertEqual(ib.cmd_dispatch(A, "", runner=gh, sleep=clock.sleep, clock=clock, submittable=True), 0)
        self.assertIn("inputs[submittable]=true", gh.argvs[-1])
        self.assertIn(f"dispatched cmux-next-ios INTERNAL {A} (base none) (submittable)", self.out.getvalue())

    def test_a_nightly_dispatch_never_sends_submittable(self):
        clock = FakeClock()
        gh = RoutedGh((0, "", ""), clock=clock)
        self.assertEqual(ib.cmd_dispatch(A, B, runner=gh, sleep=clock.sleep, clock=clock), 0)
        self.assertFalse(any("submittable" in a for a in gh.argvs[-1]))

    def test_cmux_testflight_dispatch_names_its_own_builder_on_the_same_branch(self):
        clock = FakeClock()
        gh = RoutedGh((0, "", ""), clock=clock)
        code = ib.cmd_dispatch(A, B, runner=gh, sleep=clock.sleep, clock=clock, workflow=ib.CMUX_TESTFLIGHT_WORKFLOW)
        self.assertEqual(code, 0)
        post = gh.argvs[-1]
        self.assertEqual(post[:5], ["gh", "api", "-X", "POST",
                                    "repos/manaflow-ai/cmux/actions/workflows/ios-cmux-testflight.yml/dispatches"])
        self.assertIn("ref=rc/cnx-ios-builder", post)
        self.assertIn(f"inputs[sha]={A}", post)
        self.assertIn(f"inputs[base]={B}", post)
        self.assertFalse(any("submittable" in a for a in post))
        self.assertIn(f"dispatched cmux-next-ios cmux (com.cmux.app) {A} (base {B})", self.out.getvalue())

    def test_dispatch_refuses_an_unknown_workflow_or_a_submittable_cmux_build(self):
        clock = FakeClock()
        gh = RoutedGh((0, "", ""), clock=clock)
        with self.assertRaises(ValueError):
            ib.cmd_dispatch(A, B, runner=gh, sleep=clock.sleep, clock=clock, workflow=".github/workflows/nightly.yml")
        with self.assertRaises(ValueError):
            ib.cmd_dispatch(A, B, runner=gh, sleep=clock.sleep, clock=clock, submittable=True,
                            workflow=ib.CMUX_TESTFLIGHT_WORKFLOW)
        self.assertEqual(gh.argvs, [])

    def twin_runs(self, *runs):
        return json.dumps({"workflow_runs": [
            {"id": i, "display_title": f"cmux-next-ios cmux TestFlight {sha}", "status": status, "conclusion": conclusion,
             "created_at": created, "head_sha": "f" * 40} for i, (sha, status, conclusion, created) in enumerate(runs, 1)]})

    def test_twin_starts_the_cmux_build_of_internals_commit(self):
        clock = FakeClock()
        gh = RoutedGh((0, self.twin_runs((B, "completed", "success", "2026-12-05T04:00:00Z")), ""), (0, "", ""), clock=clock)
        now = dt.datetime(2026, 12, 5, 6, 0, tzinfo=dt.timezone.utc)
        with mock.patch.object(ib.time, "time", clock):
            self.assertEqual(ib.cmd_twin(A, B, runner=gh, sleep=clock.sleep, now=now), 0)
        self.assertIn("repos/manaflow-ai/cmux/actions/workflows/ios-cmux-testflight.yml/runs?per_page=50", gh.argvs[0])
        self.assertIn("repos/manaflow-ai/cmux/actions/workflows/ios-cmux-testflight.yml/dispatches", gh.argvs[-1])
        self.assertIn(f"inputs[sha]={A}", gh.argvs[-1])

    def test_twin_keeps_internals_head_rules(self):
        now = dt.datetime(2026, 12, 5, 6, 0, tzinfo=dt.timezone.utc)
        run = lambda sha, status, conclusion, at: {"id": 1, "sha": sha, "status": status, "conclusion": conclusion,  # noqa: E731
                                                   "created_at": at}
        self.assertTrue(ib.twin(A, [], now).build)
        self.assertIn("already in cmux", ib.twin(A, [run(A, "completed", "success", "2026-12-05T01:00:00Z")], now).reason)
        self.assertIn("queued or running", ib.twin(A, [run(A, "queued", None, "2026-12-05T05:59:00Z")], now).reason)
        self.assertIn("retries after", ib.twin(A, [run(A, "completed", "failure", "2026-12-05T05:00:00Z")], now).reason)
        self.assertTrue(ib.twin(A, [run(A, "completed", "failure", "2026-12-04T20:00:00Z")], now).build)
        self.assertTrue(ib.twin(A, [run(A, "completed", "cancelled", "2026-12-05T05:59:00Z")], now).build)
        failing = [run(B, "completed", "failure", "2026-12-05T05:50:00Z"), run("c" * 40, "completed", "failure",
                                                                             "2026-12-05T05:00:00Z")]
        self.assertIn("BLOCKED: 2 cmux builds failed in a row", ib.twin(A, failing, now).reason)

    def test_twin_skips_without_dispatching(self):
        clock = FakeClock()
        gh = RoutedGh((0, self.twin_runs((A, "in_progress", None, "2026-12-05T05:59:00Z")), ""), clock=clock)
        now = dt.datetime(2026, 12, 5, 6, 0, tzinfo=dt.timezone.utc)
        self.assertEqual(ib.cmd_twin(A, B, runner=gh, sleep=clock.sleep, now=now), 0)
        self.assertFalse(any("dispatches" in " ".join(a) for a in gh.argvs))
        self.assertIn("skip: a cmux build of", self.out.getvalue())

    def test_dispatch_that_never_gets_through_is_red(self):
        clock = FakeClock()
        code = ib.cmd_dispatch(A, "", runner=RoutedGh(RATE_LIMITED, clock=clock), sleep=clock.sleep, clock=clock)
        self.assertEqual(code, 1)
        self.assertIn("::error title=cmux INTERNAL dispatch lost::", self.out.getvalue())

    def output_file(self):
        import tempfile
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        out = Path(tmp.name) / "out"
        out.write_text("")
        return out

    def test_a_spent_quota_reads_again_on_the_fallback_token_and_plans(self):
        """2026-11-25 21:35Z and 21:38Z: the shared GITHUB_TOKEN quota was spent and two decides in a row
        skipped. A rate limit on GH_TOKEN now reads again on GH_FALLBACK_TOKEN and the plan goes on."""
        seen = []

        def gh(argv, **kw):
            seen.append(os.environ.get("GH_TOKEN"))
            if os.environ.get("GH_TOKEN") == "app":
                return subprocess.CompletedProcess(argv, *RATE_LIMITED)
            return subprocess.CompletedProcess(argv, 0, RUNS_JSON if "runs" in argv[-1] else "[]", "")
        with mock.patch.object(ib, "_show", return_value="x"), \
                mock.patch.object(ib, "builder_has_script", return_value=True), \
                mock.patch.object(ib, "builder_tip", return_value=None), \
                mock.patch.object(ib, "changed_files", return_value=["cmux-next-ios/App/A.swift"]), \
                mock.patch.dict(os.environ, {"GITHUB_OUTPUT": "", "GH_TOKEN": "app", "GH_FALLBACK_TOKEN": "wf"}):
            code = ib.cmd_plan(B, ".", runner=gh, sleep=lambda _s: None)
        self.assertEqual(code, 0)
        self.assertIn("app", seen)
        self.assertIn("wf", seen)
        self.assertIn("reading again with GH_FALLBACK_TOKEN", self.out.getvalue())
        self.assertNotIn("skip: GitHub API rate-limited", self.out.getvalue())

    def test_both_tokens_spent_waits_then_builds_the_head(self):
        """Both tokens spent: the plan waits out the limit, then fails open instead of going blind."""
        clock = FakeClock()
        out = self.output_file()
        with mock.patch.object(ib, "_show", return_value="x"), \
                mock.patch.object(ib, "builder_has_script", return_value=True), \
                mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out), "GH_TOKEN": "app", "GH_FALLBACK_TOKEN": "wf"}):
            code = ib.cmd_plan(A, ".", runner=RoutedGh(RATE_LIMITED, reset_in=None, clock=clock),
                               sleep=clock.sleep, clock=clock)
        self.assertEqual(code, 0)
        self.assertIn("build=true", out.read_text())
        self.assertNotIn("trigger blind", self.out.getvalue())

    def test_dispatch_falls_back_to_the_app_token(self):
        seen = []

        def gh(argv, **kw):
            seen.append(os.environ.get("GH_TOKEN"))
            if os.environ.get("GH_TOKEN") == "wf":
                return subprocess.CompletedProcess(argv, *RATE_LIMITED)
            return subprocess.CompletedProcess(argv, 0, "", "")
        clock = FakeClock()
        with mock.patch.dict(os.environ, {"GH_TOKEN": "wf", "GH_FALLBACK_TOKEN": "app"}):
            code = ib.cmd_dispatch(A, B, runner=gh, sleep=clock.sleep, clock=clock)
            self.assertEqual(os.environ["GH_TOKEN"], "wf")
        self.assertEqual(code, 0)
        self.assertEqual(seen[-1], "app")
        self.assertIn("trying GH_FALLBACK_TOKEN", self.out.getvalue())

    def test_other_api_errors_still_fail(self):
        gh = FakeGh((1, "", "gh: Resource not accessible by integration (HTTP 403)"))
        with self.assertRaises(subprocess.CalledProcessError):
            ib.builder_runs(runner=gh, sleep=lambda _s: None)
        self.assertEqual(gh.calls, 1)
        self.assertIn("Resource not accessible by integration", self.err.getvalue())


class PackagesLiveInTheAppTests(unittest.TestCase):
    """2026-11-11: Packages/iOS/CmuxConversation and CmuxTabsKit live in feat-cmux-next and are edited there.
    The old package branches (feat-imsg-parity-gui, feat-cmux-next-tabs-kit) are frozen; a head whose packages
    differ from them blocked cmux INTERNAL eight times between 2026-10-30 and 2026-11-11."""

    def git(self, repo, *args):
        return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, repo, files, message):
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", message)
        return self.git(repo, "rev-parse", "HEAD")

    def test_a_package_branch_behind_the_app_does_not_hold_the_build(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            up = Path(tmp) / "up"
            up.mkdir()
            self.git(up, "init", "-q", "-b", "feat-cmux-next")
            self.commit(up, {
                "cmux-next-ios/project.yml": "name: CmuxMobile\n",
                "cmux-next-ios/scripts/check-tabskit-sync.sh":
                    'pairs=(\n  "Packages/iOS/CmuxConversation feat-imsg-parity-gui"\n)\n',
                "Packages/iOS/CmuxConversation/a.swift": "1",
            }, "base")
            self.git(up, "branch", "feat-imsg-parity-gui")
            head = self.commit(up, {"Packages/iOS/CmuxConversation/a.swift": "2"}, "fix in the app's own copy")
            work = Path(tmp) / "work"
            subprocess.run(["git", "clone", "-q", "--no-local", str(up), str(work)], check=True, capture_output=True)
            out = Path(tmp) / "out"
            out.write_text("")
            with mock.patch.object(ib, "builder_runs", return_value=[]), \
                    mock.patch.object(ib, "yolo_shas", return_value=set()), \
                    mock.patch.object(ib, "builder_has_script", return_value=True), \
                    mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
                code = ib.cmd_plan(head, str(work))
            self.assertEqual(code, 0)
            self.assertIn("build=true", out.read_text())


class TriggerRunnerTests(unittest.TestCase):
    def test_push_decision_takes_the_one_linux_label(self):
        workflow = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()
        runs_on = next(line.strip() for line in workflow.splitlines()
                       if line.strip().startswith("runs-on:"))
        self.assertIn("'ubuntu-24.04'", runs_on)
        # The one Linux label (scripts/ci/one_linux_label.py), an owned pool sized by load, never a fixed
        # Blacksmith size that can stall (tests/test_ci_linux_single_size.py).
        self.assertNotIn("32vcpu", runs_on)
        self.assertNotIn("vars.LINUX_RUNNER", runs_on)
        # The one cmux-linux label (cmux#48644), never a pool variable.
        self.assertNotIn("fromJSON(vars.RUNNER_POOLS).linux)", runs_on)
        self.assertTrue(runs_on.endswith("|| 'cmux-linux' }}"), runs_on)

    def test_a_persons_dispatch_is_not_replaced_by_the_next_push(self):
        """Run 44328490608: a person's dispatch waited behind a running decide and the next push replaced it."""
        workflow = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()
        group = next(line.strip() for line in workflow.splitlines() if line.strip().startswith("group:"))
        self.assertIn("github.event_name == 'workflow_dispatch' && '-dispatch'", group)
        self.assertIn("cancel-in-progress: false", workflow)

    def test_the_decide_job_outlasts_both_api_waits_and_dispatches_with_them(self):
        """2026-11-25: a spent API limit dropped heads; the plan and the dispatch now wait it out in the job."""
        workflow = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()
        decide = workflow.split("\n  decide:\n", 1)[1].split("\n  yolo:\n", 1)[0]
        minutes = int(re.search(r"timeout-minutes: (\d+)", decide).group(1))
        waits = (ib.PLAN_API_WAIT + ib.DISPATCH_API_WAIT).total_seconds() / 60
        self.assertGreaterEqual(minutes, waits + 5)
        self.assertIn('ios_internal_builder.py dispatch --sha "$HEAD_SHA" --base "$BASE_SHA"', decide)
        self.assertNotIn("gh workflow run ios-internal-nightly.yml", decide)

class GuardedHead(unittest.TestCase):
    """The builder builds the newest commit that passed the iPhone Release compile guard (Leo, 2026-11-29: "you guys
    absolutely need to be rushing to fix compile breaks man and compile breaking logic needs to be part of
    fast-guards absolutely")."""

    C = [c * 40 for c in "54321"]  # newest first

    def pick(self, touches, verdicts):
        return ib.guarded_head(self.C, lambda s: s in touches, lambda s: verdicts.get(s))

    def test_head_that_passed_builds(self):
        head, _ = self.pick(set(self.C), {self.C[0]: "success"})
        self.assertEqual(head, self.C[0])

    def test_failed_head_builds_the_newest_older_pass(self):
        # run 46102799288's class: the head does not compile; the commit under it did.
        head, why = self.pick(set(self.C), {self.C[0]: "failure", self.C[1]: "success"})
        self.assertEqual(head, self.C[1])
        self.assertIn("failure", why)

    def test_pending_head_is_not_built_ahead_of_its_verdict(self):
        head, _ = self.pick(set(self.C), {self.C[0]: "pending", self.C[1]: "success"})
        self.assertEqual(head, self.C[1])

    def test_non_ios_commits_on_a_pass_ride_along(self):
        # C0 and C1 change nothing the archive compiles; C2 passed: the newest commit, C0, builds.
        head, _ = self.pick({self.C[2], self.C[3]}, {self.C[2]: "success"})
        self.assertEqual(head, self.C[0])

    def test_non_ios_commits_on_a_failure_do_not(self):
        head, _ = self.pick({self.C[2], self.C[3]}, {self.C[2]: "failure", self.C[3]: "success"})
        self.assertEqual(head, self.C[3])

    def test_no_pass_in_the_window_builds_nothing(self):
        head, why = self.pick(set(self.C), {c: "failure" for c in self.C})
        self.assertIsNone(head)
        self.assertIn("no commit", why)

    def test_guard_not_running_fails_open_to_the_head(self):
        head, why = self.pick(set(self.C), {})
        self.assertEqual(head, self.C[0])
        self.assertIn("fail open", why)

    def test_guard_paths_match_the_workflow_push_paths(self):
        import yaml
        doc = yaml.safe_load((ROOT / ".github/workflows/cmux-next-ios-release-compile.yml").read_text())
        paths = [p for p in doc[True]["push"]["paths"] if not p.startswith("!")]
        self.assertEqual(tuple(paths), ib.GUARD_PATHS)
        self.assertTrue(ib.guarded_path("Packages/Shared/CmuxDeviceHub/Sources/X.swift"))
        self.assertTrue(ib.guarded_path("scripts/cmux-next/gen-device-glyph-swift.py"))
        self.assertFalse(ib.guarded_path("cmux-next-ios/README.md"))
        self.assertFalse(ib.guarded_path("Packages/macOS/CmuxNext/Sources/A.swift"))

    def test_trigger_turns_the_guard_on_and_reads_enough_history(self):
        text = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()
        self.assertIn("IOS_INTERNAL_GUARD: ${{ vars.IOS_INTERNAL_GUARD || '1' }}", text)
        self.assertIn(f"fetch-depth: {ib.GUARD_DEPTH}", text)
        self.assertIn("HEAD_SHA: ${{ steps.plan.outputs.head }}", text)


if __name__ == "__main__":
    unittest.main()
