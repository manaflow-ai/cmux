#!/usr/bin/env python3
"""scripts/ci/default_render_guard.py: a change that moves a default native.txt draws updates native.txt too.

Eight pull requests (2026-11-27..12-03) moved a sidebar preference or a toggle or choice tunable default that
Packages/macOS/CmuxNext/Tests/Fixtures/default-render/native.txt draws and left the file as it was, so
DefaultRenderBaselineTests stayed red on feat-cmux-next. Each case below is one way they did it, and its fix.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/default_render_guard.py"
DEFAULTS_GUARD = ROOT / "scripts/ci/defaults_guard.py"
ENV = git_fixture_env.write_env({**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                                 "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"})
BASELINE = "Packages/macOS/CmuxNext/Tests/Fixtures/default-render/native.txt"
TUNABLES = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/SidebarTunables.swift"
OTHER = "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/MovedTunables.swift"
VARIANTS = "Packages/macOS/CmuxNext/Sources/CmuxNextDesignTokens/Tunables/VariantSwitch+Registry.swift"
PREFERENCES = "Packages/macOS/CmuxNext/Sources/CmuxNextDesignTokens/SidebarSectionsPreferences.swift"
SCHEMA = "schemas/settings/source/sidebar.json"

TUNABLE_SOURCE = """enum SidebarTunables {
    public static let taskProgress = Tunable<Bool>.toggle(
        "sidebar.taskProgress", .sidebar, "Task progress", help: "a { brace in help",
        default: true, code: "SidebarTunables.taskProgress")
    static let look = Tunable<SidebarLook>.choice("sidebar.look", .sidebar, "Look", default: .plain, code: "x")
    static let flight = Tunable<Bool>.toggle("sidebar.flight", .sidebar, "Flight", default: devDefault, code: "y")
    static let width = Tunable<Double>.number("sidebar.width", .sidebar, "Width", default: 4, code: "z")
}
"""
VARIANT_SOURCE = """nonisolated extension VariantSwitch {
    public static let browserDRMFallback = VariantSwitch("browser.drmFallback", default: "learned",
        ("off", "Before"), ("learned", "After"), help: "What a tab does.")
}
"""
PREFERENCES_SOURCE = """public nonisolated enum SidebarMinimalMode: String { case off }

public nonisolated struct SidebarSectionsPreferences: Hashable, Sendable {
    public static let maxShareSum = 0.9
    /// `sidebar.showSearchButton`
    public var showSearchButton = true
    public var minimalMode: SidebarMinimalMode = .off
    public var hidesTop: Bool { minimalMode == .off }
    public init() {}
}
"""
SCHEMA_SOURCE = """{"lists": [{"rows": [
  {"key": "sidebar.showSearchButton", "kind": "bool", "default": true},
  {"key": "sidebar.workspaceRow.statusPlacement", "kind": "enum", "default": "trailing"},
  {"key": "sidebar.look", "kind": "enum", "default": "cmux"},
  {"key": "sidebar.groupHeader.memberCount", "kind": "bool", "default": false}
]}]}
"""
NATIVE = """# header
## sidebar preferences
sidebar.showSearchButton = true
sidebar.minimalMode = off
sidebar.workspaceRow = WorkspaceRowPreferences(statusPlacement: trailing)
sidebar.look = quiet
sidebar.groupHeaderMemberCount = false
## looks and arms (toggle and choice tunables)
tunable sidebar.look = .plain
tunable sidebar.taskProgress = true
tunable variants.browser.drmFallback = .learned
"""


class DefaultRenderGuard(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        self.git("init", "-q", "-b", "main")
        for path, text in ((TUNABLES, TUNABLE_SOURCE), (VARIANTS, VARIANT_SOURCE), (PREFERENCES, PREFERENCES_SOURCE),
                           (SCHEMA, SCHEMA_SOURCE), (BASELINE, NATIVE)):
            self.write(path, text)
        self.base = self.commit("base")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), *args], env=ENV, text=True, capture_output=True,
                              check=True).stdout.strip()

    def write(self, path: str, text: str) -> None:
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(text, encoding="utf-8")

    def edit(self, path: str, old: str, new: str) -> None:
        text = (self.repo / path).read_text(encoding="utf-8")
        self.assertIn(old, text)
        self.write(path, text.replace(old, new))

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def check(self) -> subprocess.CompletedProcess:
        self.commit("change")
        return subprocess.run(["python3", "-I", str(SCRIPT), "--repo", str(self.repo), "--base", self.base,
                               "--head", "HEAD"], env=ENV, text=True, capture_output=True)

    def refused(self, *needles: str) -> None:
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for needle in needles:
            self.assertIn(needle, result.stdout)
        self.assertIn("CMUX_UPDATE_DEFAULT_RENDER=1", result.stdout)
        self.assertIn("commit native.txt with the change", result.stdout)

    def passed(self) -> None:
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # A toggle or choice default that moves (#57694 turned settings.diagnosticToast off).
    def test_a_tunable_default_that_moves_without_its_line_is_refused_at_its_declaration(self):
        self.edit(TUNABLES, "default: .plain", "default: .glass")
        self.refused(f"error: {TUNABLES}:5: the default of tunable sidebar.look moves from .plain to .glass",
                     "`tunable sidebar.look = .plain`")

    def test_a_tunable_default_that_moves_with_its_line_passes(self):
        self.edit(TUNABLES, "default: true,", "default: false,")
        self.edit(BASELINE, "tunable sidebar.taskProgress = true", "tunable sidebar.taskProgress = false")
        self.passed()

    def test_a_nonliteral_default_and_a_number_tunable_are_never_judged(self):
        self.edit(TUNABLES, "default: devDefault", "default: !devDefault")
        self.edit(TUNABLES, "default: 4,", "default: 6,")
        self.passed()

    # A new toggle, choice or variant switch (#63692 hostPressure.gauges, #73364 variants.browser.drmFallback).
    def test_a_new_tunable_without_a_line_is_refused(self):
        self.edit(TUNABLES, "}\n", '    static let gauges = Tunable<Gauges>.choice("hostPressure.gauges", .sidebar, '
                                   '"Gauges", default: .off, code: "g")\n}\n')
        self.refused("new tunable hostPressure.gauges", "TunableCatalog.all")

    def test_a_new_variant_switch_without_a_line_is_refused(self):
        self.edit(VARIANTS, "\n}\n", '\n    static let t = VariantSwitch("terminal.digestRepair", default: "on",\n'
                                     '        ("on", "a"), ("off", "b"), help: "c")\n}\n')
        self.refused(f"{VARIANTS}:4: new tunable variants.terminal.digestRepair")

    def test_a_new_tunable_with_its_line_passes(self):
        self.edit(TUNABLES, "}\n", '    static let gauges = Tunable<Gauges>.choice("hostPressure.gauges", .sidebar, '
                                   '"Gauges", default: .off, code: "g")\n}\n')
        self.edit(BASELINE, "tunable sidebar.look", "tunable hostPressure.gauges = .off\ntunable sidebar.look")
        self.passed()

    def test_a_tunable_moved_to_another_file_is_not_new(self):
        source = (self.repo / TUNABLES).read_text(encoding="utf-8")
        moved = source.split("\n")[1:5]
        self.write(TUNABLES, source.replace("\n".join(moved) + "\n", ""))
        self.write(OTHER, "enum Moved {\n" + "\n".join(moved) + "\n}\n")
        self.passed()

    # A removed tunable (#55935 removed agent.sessionStatus and sidebar.taskProgress).
    def test_a_removed_tunable_whose_line_stays_is_refused(self):
        source = (self.repo / TUNABLES).read_text(encoding="utf-8")
        self.write(TUNABLES, source.replace("\n".join(source.split("\n")[1:4]) + "\n", ""))
        self.refused("tunable sidebar.taskProgress is removed", "`tunable sidebar.taskProgress = true`")

    def test_a_removed_tunable_with_its_line_removed_passes(self):
        source = (self.repo / TUNABLES).read_text(encoding="utf-8")
        self.write(TUNABLES, source.replace("\n".join(source.split("\n")[1:4]) + "\n", ""))
        self.edit(BASELINE, "tunable sidebar.taskProgress = true\n", "")
        self.passed()

    # A sidebar preference added or removed (#59065 profileMenuStyle, #55721 showAutomaticSessions).
    def test_a_new_stored_preference_without_a_line_is_refused(self):
        self.edit(PREFERENCES, "    public init() {}", "    public var profileMenuStyle: ProfileMenuStyle = .app\n"
                                                       "    public init() {}")
        self.refused(f"{PREFERENCES}:9: new sidebar preference profileMenuStyle", "`sidebar.profileMenuStyle = `")

    def test_a_new_computed_or_static_property_is_not_drawn(self):
        self.edit(PREFERENCES, "    public init() {}", "    public var hidesBottom: Bool {\n        true\n    }\n"
                                                       "    public static var shared = SidebarSectionsPreferences()\n"
                                                       "    public init() {}")
        self.passed()

    def test_a_removed_preference_whose_line_stays_is_refused(self):
        self.edit(PREFERENCES, "    public var minimalMode: SidebarMinimalMode = .off\n", "")
        self.refused("sidebar preference minimalMode is removed", "`sidebar.minimalMode = off`")

    def test_a_new_preference_with_its_line_passes(self):
        self.edit(PREFERENCES, "    public init() {}", "    public var noFade = false\n    public init() {}")
        self.edit(BASELINE, "sidebar.minimalMode = off\n", "sidebar.minimalMode = off\nsidebar.noFade = false\n")
        self.passed()

    # A sidebar setting's default (#53441 brought the Search button back on by default).
    def test_a_sidebar_setting_default_that_moves_without_its_line_is_refused(self):
        self.edit(SCHEMA, '"kind": "bool", "default": true', '"kind": "bool", "default": false')
        self.refused("setting sidebar.showSearchButton: its default moves from true to false",
                     "`sidebar.showSearchButton = true`")

    def test_a_nested_sidebar_setting_moves_its_parent_line(self):
        self.edit(SCHEMA, '"default": "trailing"', '"default": "leading"')
        self.refused("setting sidebar.workspaceRow.statusPlacement", "`sidebar.workspaceRow = ")
        self.edit(BASELINE, "statusPlacement: trailing", "statusPlacement: leading")
        self.passed()

    def test_a_change_that_touches_no_default_passes(self):
        self.edit(TUNABLES, "a { brace in help", "a brace in the help")
        self.write("Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift", "struct App {}\n")
        self.passed()

    def test_a_tree_without_the_baseline_is_not_judged(self):
        (self.repo / BASELINE).unlink()
        self.edit(TUNABLES, "default: .plain", "default: .glass")
        self.passed()

    # Review of #75495: a gate that refuses what regenerating cannot fix holds a pull request for good.
    def test_a_revert_to_the_value_native_txt_already_draws_passes(self):
        self.edit(TUNABLES, "default: true,", "default: false,")
        self.base = self.commit("a default moved without its line (the stale baseline #75400 fixed)")
        self.edit(TUNABLES, "default: false,", "default: true,")
        self.passed()

    def test_a_setting_that_shares_a_line_name_but_not_its_value_passes(self):
        # The `sidebar.look` setting ("cmux") is not the `look` preference (`sidebar.sectionLook`, drawn `quiet`).
        self.edit(SCHEMA, '"default": "cmux"', '"default": "classic"')
        self.passed()

    def test_a_nested_setting_drawn_in_camel_case_is_refused(self):
        self.edit(SCHEMA, '"kind": "bool", "default": false', '"kind": "bool", "default": true')
        self.refused("setting sidebar.groupHeader.memberCount: its default moves from false to true",
                     "`sidebar.groupHeaderMemberCount = false`")

    def test_a_preference_literal_default_that_moves_without_its_line_is_refused(self):
        self.edit(PREFERENCES, "public var showSearchButton = true", "public var showSearchButton = false")
        self.refused("the default of sidebar preference showSearchButton moves from true to false")

    def test_a_new_let_preference_without_its_line_is_refused(self):
        self.edit(PREFERENCES, "    public init() {}", "    public let maxRows = 5\n    public init() {}")
        self.refused("new sidebar preference maxRows")

    def test_a_new_tunable_whose_key_is_only_a_string_elsewhere_is_refused(self):
        self.write("Packages/macOS/CmuxNext/Sources/CmuxNextApp/Keys.swift", 'let key = "sidebar.lanes"\n')
        self.base = self.commit("the key as a plain string")
        self.edit(TUNABLES, "    static let width", '    static let lanes = Tunable<Bool>.toggle("sidebar.lanes", '
                  '.sidebar, "Lanes", default: false, code: "w")\n    static let width')
        self.refused("new tunable sidebar.lanes")

    def test_the_fast_gates_run_it_against_the_merge(self):
        gates = (ROOT / "scripts/ci/cmux_next_fast_gates.py").read_text(encoding="utf-8")
        self.assertIn('"scripts/ci/default_render_guard.py", "--base", base, "--head", merge', gates)
        self.assertTrue(DEFAULTS_GUARD.is_file())


if __name__ == "__main__":
    unittest.main()
