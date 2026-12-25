#!/usr/bin/env python3
"""Tests for check-appkit-nil-arguments.py: a nonnull override of an AppKit method macOS calls with nil fails (the
macOS 14.0 launch crash, ShellWindow.addChildWindow); an optional one passes, and so does the tree."""
# guard-inputs: scripts/cmux-next/check-appkit-nil-arguments.py scripts/cmux-next/check-appkit-init-traps.py
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): it drops inherited
# GIT_DIR / GIT_INDEX_FILE / GIT_CONFIG redirects and turns off git's background maintenance in temp repos.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), '..', '..', '..', 'tests', "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

_spec = importlib.util.spec_from_file_location(
    "appkit_nil_arguments", Path(__file__).resolve().parents[1] / "check-appkit-nil-arguments.py"
)
checker = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = checker
_spec.loader.exec_module(checker)

REL = "Packages/macOS/CmuxNext/Sources/M/W.swift"


class AppKitNilArgumentTests(unittest.TestCase):
    def test_the_macos_14_0_launch_crash_fails(self) -> None:
        crashed = """\
final class ShellWindow: NSWindow {
    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
        ChildWindowPolicy.admit(childWin, parent: self)
        super.addChildWindow(childWin, ordered: place)
    }
    override func removeChildWindow(_ childWin: NSWindow) { super.removeChildWindow(childWin) }
}
"""
        hits = checker.hits_in_source(crashed, REL)
        self.assertEqual([h.split(":")[1] for h in hits], ["2", "6"])
        self.assertIn("addChildWindow", hits[0])

    def test_modifiers_and_a_qualified_type_still_fail(self) -> None:
        source = "package final class P: NSPanel {\n    package override func addChildWindow(_ w: AppKit.NSWindow, ordered o: NSWindow.OrderingMode) {}\n}\n"
        self.assertEqual(len(checker.hits_in_source(source, REL)), 1)

    def test_an_optional_child_passes(self) -> None:
        fixed = """\
final class ShellWindow: NSWindow {
    override func addChildWindow(_ childWin: NSWindow?, ordered place: NSWindow.OrderingMode) {
        guard let childWin else { return }
        super.addChildWindow(childWin, ordered: place)
    }
    override func removeChildWindow(_ childWin: NSWindow?) { guard let childWin else { return }; super.removeChildWindow(childWin) }
}
"""
        self.assertEqual(checker.hits_in_source(fixed, REL), [])

    def test_comments_strings_calls_and_a_reviewed_allow_pass(self) -> None:
        source = """\
// override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode)
let text = "override func removeChildWindow(_ w: NSWindow)"
window.addChildWindow(panel, ordered: .above)
final class W: NSWindow {
    // crash-allow: this window is never key, so the text cursor accessory never adds to it
    override func removeChildWindow(_ childWin: NSWindow) { super.removeChildWindow(childWin) }
}
"""
        self.assertEqual(checker.hits_in_source(source, REL), [])

    def test_the_tree_is_clean(self) -> None:
        self.assertEqual(checker.check_root(checker.traps.ROOT, []), [])

    def test_files_without_a_checked_method_skip_the_parser(self) -> None:
        with mock.patch.object(checker.traps, "strip_comments_and_strings") as strip:
            self.assertEqual(checker.hits_in_source("override func unrelated() {}\n", REL), [])
        strip.assert_not_called()



    def test_git_grep_fast_path_handles_deleted_symlink_and_color_config(self) -> None:
        import os
        import subprocess
        import tempfile

        bad = 'final class W: NSWindow { override func addChildWindow(_ c: NSWindow, ordered: NSWindow.OrderingMode) {} }\n'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(['git', '-C', str(root), 'init', '-q'], check=True)
            mod = root / 'Packages/macOS/CmuxNext/Sources/M'
            mod.mkdir(parents=True)
            (mod / 'Real.swift').write_text(bad)
            (mod / 'Deleted.swift').write_text(bad)
            ext = root / 'ext_nil.swift'
            ext.write_text(bad.replace('addChildWindow', 'removeChildWindow'))
            (mod / 'Sym.swift').symlink_to(ext)
            subprocess.run(['git', '-C', str(root), 'add', 'Packages'], check=True)
            (mod / 'Deleted.swift').unlink()

            prev_cfg = os.environ.get('GIT_CONFIG_PARAMETERS')
            os.environ['GIT_CONFIG_PARAMETERS'] = "'color.ui=always' 'color.grep=always'"
            try:
                hits = checker.check_root(root, [])
            finally:
                if prev_cfg is None:
                    os.environ.pop('GIT_CONFIG_PARAMETERS', None)
                else:
                    os.environ['GIT_CONFIG_PARAMETERS'] = prev_cfg
            self.assertEqual(len(hits), 2, hits)
            self.assertTrue(any('Real.swift' in h for h in hits), hits)
            self.assertTrue(any('Sym.swift' in h for h in hits), hits)


if __name__ == "__main__":
    unittest.main()
