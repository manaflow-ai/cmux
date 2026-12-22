#!/usr/bin/env python3
"""Tests for check-appkit-init-traps.py: the PR #71504 MenuFieldEditor trap and sibling AppKit traps fail; safe shapes pass."""
# guard-inputs: scripts/cmux-next/check-appkit-init-traps.py
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): it drops inherited
# GIT_DIR / GIT_INDEX_FILE / GIT_CONFIG redirects and turns off git's background maintenance in temp repos.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), '..', '..', '..', 'tests', "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

_spec = importlib.util.spec_from_file_location(
    "appkit_init_traps", Path(__file__).resolve().parents[1] / "check-appkit-init-traps.py"
)
checker = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = checker
_spec.loader.exec_module(checker)


class AppKitInitTrapTests(unittest.TestCase):
    def check(self, source: str, rel: str = "Packages/macOS/CmuxNext/Sources/M/A.swift") -> list[str]:
        return checker.hits_in_source(source, rel)

    def test_pr_71504_menu_field_editor_crash_fails(self) -> None:
        crashed = """\
public final class MenuFieldEditor: NSTextView {
    public init() {
        super.init(frame: .zero)
        isFieldEditor = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }
}
"""
        hits = self.check(crashed)
        self.assertEqual(len(hits), 1)
        self.assertIn(":3:", hits[0])
        self.assertIn("init(frame:textContainer:)", hits[0])

    def test_nstextview_super_init_zero_and_using_tlm_fail_without_override(self) -> None:
        zero = """\
final class BadA: NSTextView {
    init() {
        super.init()
    }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        tlm = """\
final class BadB: AppKit.NSTextView {
    init() {
        super.init(usingTextLayoutManager: false)
    }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        self.assertEqual(len(self.check(zero)), 1)
        self.assertEqual(len(self.check(tlm)), 1)

    def test_nstextview_parenthesized_frame_with_text_container_passes(self) -> None:
        valid_with_parens = """\
final class ReadmeView: NSTextView {
    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10), textContainer: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        self.assertEqual(self.check(valid_with_parens), [])

        invalid_with_parens = """\
final class BadFramedView: NSTextView {
    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10))
    }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        hits = self.check(invalid_with_parens)
        self.assertEqual(len(hits), 1)
        self.assertIn("init(frame:textContainer:)", hits[0])

    def test_nstextview_safe_shapes_pass(self) -> None:
        convenience = """\
public final class MenuFieldEditor: NSTextView {
    public convenience init() {
        self.init(frame: .zero)
    }
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isFieldEditor = true
    }
    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        isFieldEditor = true
    }
    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }
}
"""
        overridden = """\
final class AppStoreMarkdownView: NSTextView, NSTextViewDelegate {
    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10), textContainer: nil)
    }
    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        inherited = """\
final class TextBoxTextView: NSTextView {
    override func keyDown(with event: NSEvent) { super.keyDown(with: event) }
}
"""
        for src in (convenience, overridden, inherited):
            self.assertEqual(self.check(src), [], f"unexpected hit in:\n{src}")

    def test_nsview_nscell_and_controller_super_init_traps_fail(self) -> None:
        cases = [
            ("final class V: NSView { init(x: Int) { super.init() } }", "init(frame:)"),
            ("final class F: NSTextField { init(x: Int) { super.init() } }", "init(frame:)"),
            ("final class W: NSColorWell { init(x: Int) { super.init() } }", "init(frame:)"),
            ("final class T: NSTableCellView { init(x: Int) { super.init() } }", "init(frame:)"),
            ("final class C: NSTextFieldCell { init(x: Int) { super.init() } }", "init(textCell:)"),
            ("final class VC: NSViewController { init(x: Int) { super.init() } }", "init(nibName:bundle:)"),
            ("final class WC: NSWindowController { init(x: Int) { super.init() } }", "init(window:)"),
        ]
        for src, expected_init in cases:
            hits = self.check(src)
            self.assertEqual(len(hits), 1, f"expected 1 hit for: {src}")
            self.assertIn(expected_init, hits[0])

    def test_transitive_swift_subclass_resolution(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_file = root / "Packages/macOS/CmuxNext/Sources/M/Base.swift"
            base_file.parent.mkdir(parents=True)
            base_file.write_text(
                "open class BaseEditor: NSTextView {\n"
                "    public convenience init() { self.init(frame: .zero) }\n"
                "}\n"
                "open class CustomZeroView: NSView {\n"
                "    public init() { super.init(frame: .zero) }\n"
                "    public required init?(coder: NSCoder) { fatalError() }\n"
                "}\n"
            )
            sub_file = root / "Packages/macOS/CmuxNext/Sources/M/Sub.swift"
            sub_file.write_text(
                "final class BadSubEditor: BaseEditor {\n"
                "    init() { super.init(frame: .zero) }\n"
                "    required init?(coder: NSCoder) { fatalError() }\n"
                "}\n"
                "final class SafeSubView: CustomZeroView {\n"
                "    init(x: Int) { super.init() }\n"
                "    required init?(coder: NSCoder) { fatalError() }\n"
                "}\n"
            )
            hits = checker.check_root(root)
            self.assertEqual(len(hits), 1)
            self.assertIn("BadSubEditor: BaseEditor -> NSTextView", hits[0])

    def test_nsview_and_cell_safe_shapes_pass(self) -> None:
        safe = """\
final class GoodView: NSView {
    init(x: Int) { super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
}
final class GoodConvenienceView: NSView {
    convenience init(x: Int) { self.init(frame: .zero) }
}
final class GoodCell: NSTextFieldCell {
    init(x: Int) { super.init(textCell: "") }
    required init?(coder: NSCoder) { fatalError() }
}
final class GoodVC: NSViewController {
    init(x: Int) { super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        self.assertEqual(self.check(safe), [])

    def test_comments_strings_and_nested_classes_do_not_bleed(self) -> None:
        src = """\
final class Outer: NSTextView {
    // super.init(frame: .zero)
    let doc = "super.init(frame: .zero)"
    final class InnerHelper: NSObject {
        override init() { super.init() }
    }
    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }
    required init?(coder: NSCoder) { fatalError() }
}
final class OuterBadWithSafeInner: NSTextView {
    final class InnerSafe: NSTextView {
        override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
            super.init(frame: frameRect, textContainer: container)
        }
        required init?(coder: NSCoder) { fatalError() }
    }
    init() {
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
}
"""
        hits = self.check(src)
        self.assertEqual(len(hits), 1)
        self.assertIn("OuterBadWithSafeInner", hits[0])

    def test_git_checkout_scans_tracked_files_only_and_skips_untracked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            tracked = root / "Packages/macOS/CmuxNext/Sources/M/TrackedBad.swift"
            tracked.parent.mkdir(parents=True)
            tracked.write_text("final class TrackedBad: NSTextView { init() { super.init(frame: .zero) } }\n")
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            untracked = root / "Packages/macOS/CmuxNext/Sources/M/UntrackedBad.swift"
            untracked.write_text("final class UntrackedBad: NSTextView { init() { super.init(frame: .zero) } }\n")
            hits = checker.check_root(root)
            self.assertEqual(len(hits), 1)
            self.assertIn("TrackedBad.swift", hits[0])
            self.assertNotIn("UntrackedBad.swift", hits[0])

    def test_check_root_skips_build_dir_in_non_git_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bad = root / "Packages/macOS/CmuxNext/Sources/M/Bad.swift"
            bad.parent.mkdir(parents=True)
            bad.write_text("final class Bad: NSTextView { init() { super.init(frame: .zero) } }\n")
            ignored = root / "Packages/macOS/CmuxNext/.build/Derived.swift"
            ignored.parent.mkdir(parents=True)
            ignored.write_text("final class Ignored: NSTextView { init() { super.init(frame: .zero) } }\n")
            hits = checker.check_root(root)
            self.assertEqual(len(hits), 1)
            self.assertIn("Bad.swift", hits[0])

    def test_menu_item_with_own_designated_init_fails_copy_trap(self) -> None:
        # -[NSMenuItem copyWithZone:] (and -[NSMenu copyWithZone:] for every item) sends -init to the item's
        # class, which forwards to initWithTitle:action:keyEquivalent:. A subclass with its own designated init
        # has a trap stub there, so `item.copy()` or copying its menu aborts (probed on macOS 27).
        trapping = """\
nonisolated final class SwitcherMenuItem: NSMenuItem {
    let handler: (() -> Void)?

    init(title: String, handler: (() -> Void)?) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc func fire() { handler?() }
}
"""
        hits = self.check(trapping)
        self.assertEqual(len(hits), 1)
        self.assertIn(":1:", hits[0])
        self.assertIn("SwitcherMenuItem: NSMenuItem", hits[0])
        self.assertIn("init(title:action:keyEquivalent:)", hits[0])
        self.assertIn("copy", hits[0])

    def test_other_copyable_appkit_classes_fail_copy_trap(self) -> None:
        cases = [
            ("final class M: NSMenu { init(x: Int) { super.init(title: \"\") }\n required init(coder: NSCoder) { fatalError() } }\n",
             "init(title:)"),
            ("final class T: NSToolbarItem { init(x: Int) { super.init(itemIdentifier: .init(\"x\")) } }\n",
             "init(itemIdentifier:)"),
            ("final class S: NSShadow { init(x: Int) { super.init() }\n required init?(coder: NSCoder) { nil } }\n",
             "init()"),
            ("final class B: NSBezierPath { init(x: Int) { super.init() }\n required init?(coder: NSCoder) { nil } }\n",
             "init()"),
        ]
        for src, designated in cases:
            with self.subTest(designated=designated):
                hits = self.check(src)
                self.assertEqual(len(hits), 1, hits)
                self.assertIn(f"`{designated}`", hits[0])

    def test_menu_item_declaring_only_init_coder_fails_copy_trap(self) -> None:
        # Writing `init(coder:)` is a designated init too: the class stops inheriting init(title:action:keyEquivalent:).
        src = """\
final class CoderOnly: NSMenuItem {
    required init(coder: NSCoder) { super.init(coder: coder) }
}
"""
        hits = self.check(src)
        self.assertEqual(len(hits), 1, hits)
        self.assertIn("init(title:action:keyEquivalent:)", hits[0])

    def test_copyable_safe_shapes_pass(self) -> None:
        safe = """\
final class ConvenienceItem: NSMenuItem {
    private var handler: (() -> Void)?
    convenience init(title: String, handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.handler = handler
    }
    @objc func fire() { handler?() }
}
final class OverridingItem: NSMenuItem {
    var handler: (() -> Void)?
    init(handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: "", action: nil, keyEquivalent: "")
    }
    override init(title string: String, action selector: Selector?, keyEquivalent charCode: String) {
        super.init(title: string, action: selector, keyEquivalent: charCode)
    }
    required init(coder: NSCoder) { super.init(coder: coder) }
}
final class PlainItem: NSMenuItem {
    override func copy(with zone: NSZone? = nil) -> Any { super.copy(with: zone) }
}
final class GoodShadow: NSShadow {
    override init() { super.init() }
    required init?(coder: NSCoder) { super.init(coder: coder) }
}
"""
        self.assertEqual(self.check(safe), [])

    def test_menu_item_subclass_of_project_menu_item_fails_transitively(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base = root / "Packages/macOS/CmuxNext/Sources/M/BaseItem.swift"
            base.parent.mkdir(parents=True)
            base.write_text("open class BaseItem: NSMenuItem {}\n")
            sub = root / "Packages/macOS/CmuxNext/Sources/M/SubItem.swift"
            sub.write_text(
                "final class SubItem: BaseItem {\n"
                "    init(x: Int) { super.init(title: \"\", action: nil, keyEquivalent: \"\") }\n"
                "    required init(coder: NSCoder) { fatalError() }\n"
                "}\n"
            )
            hits = checker.check_root(root)
            self.assertEqual(len(hits), 1, hits)
            self.assertIn("SubItem: BaseItem -> NSMenuItem", hits[0])

    def test_shared_and_ios_mac_ui_packages_are_scanned(self) -> None:
        # MessagesLab (Packages/Shared) ships inside cmux-next; Packages/iOS holds Mac UI targets too.
        bad = "final class Bad: NSTextView { init() { super.init(frame: .zero) } }\n"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            for rel in ("Packages/Shared/Lab/Sources/L/Bad.swift", "Packages/iOS/Conv/Sources/MacUI/Bad.swift"):
                path = root / rel
                path.parent.mkdir(parents=True)
                path.write_text(bad)
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            hits = checker.check_root(root)
            self.assertEqual(len(hits), 2, hits)




class FastPathEquivalenceTests(unittest.TestCase):
    def test_strip_comments_and_strings_fast_path_matches_reference(self) -> None:
        def ref_strip(text: str) -> str:
            out: list[str] = []
            last = 0
            i, n = 0, len(text)
            while i < n:
                match = checker._STRIP_TOK.search(text, i)
                if match is None:
                    break
                pos = match.start()
                tok = match.group(0)
                if pos > last:
                    out.append(text[last:pos])
                if tok == '//':
                    j = text.find('\n', pos + 2)
                    j = n if j < 0 else j
                    out.append(' ' * (j - pos))
                    last = i = j
                elif tok == '/*':
                    depth, j = 1, pos + 2
                    while depth:
                        bm = checker._BLOCK_COMMENT_TOK.search(text, j)
                        if bm is None:
                            j = n
                            break
                        depth += 1 if bm.group(0) == '/*' else -1
                        j = bm.end()
                    out.append(checker._blank_span(text[pos:j]))
                    last = i = j
                else:
                    hashes, quotes = match.group(1), match.group(2)
                    close = quotes + hashes
                    j = match.end()
                    if hashes:
                        end = text.find(close, j)
                        j = n if end < 0 else end + len(close)
                    else:
                        closer = checker._MULTI_CLOSE if quotes == '"""' else checker._PLAIN_CLOSE
                        while j < n:
                            cm = closer.search(text, j)
                            if cm is None:
                                j = n
                                break
                            if cm.group(0) == '\\':
                                j = cm.end() + 1
                            else:
                                j = cm.end()
                                break
                    out.append(checker._blank_span(text[pos:j]))
                    last = i = j
            if last == 0:
                return text
            if last < n:
                out.append(text[last:])
            return ''.join(out)

        samples = [
            '',
            'class A: NSView { init() {} }',
            '// comment with "quote"\nclass B: NSView {}',
            'let s = "http://not-a-comment"\nlet t = "escaped \\"quote\\" \\\\ end"',
            'let unclosed = "line1\nline2',
            'let trailing_bs = "abc\\',
            'let esc_nl = "a\\\nb" + "c"',
            '/* nested /* comment */ still */ class C: NSView {}',
            'let raw = #"hello "world" // ok"#\nclass D: NSView {}',
            'let multi = """\nline1\n\\"escaped\\"\n"""\nclass E: NSView {}',
        ]
        for sample in samples:
            with self.subTest(sample=sample):
                self.assertEqual(checker.strip_comments_and_strings(sample), ref_strip(sample))

    def test_git_grep_fast_path_handles_nested_transitive_deleted_symlink_and_color_config(self) -> None:
        import os

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(['git', '-C', str(root), 'init', '-q'], check=True)
            mod = root / 'Packages/macOS/CmuxNext/Sources/M'
            mod.mkdir(parents=True)
            (mod / 'Base.swift').write_text('open class BaseView: NSView {}\n')
            (mod / 'Outer.swift').write_text(
                'enum Outer {\n'
                '  final class NestedBad: BaseView {\n'
                '    init() { super.init() }\n'
                '  }\n'
                '}\n'
            )
            (mod / 'Deleted.swift').write_text(
                'final class DeletedBad: NSTextView { init() { super.init(frame: .zero) } }\n'
            )
            ext = root / 'ext_sym.swift'
            ext.write_text('final class SymBad: NSView { init() { super.init() } }\n')
            (mod / 'Sym.swift').symlink_to(ext)
            subprocess.run(['git', '-C', str(root), 'add', 'Packages'], check=True)
            (mod / 'Deleted.swift').unlink()

            prev_cfg = os.environ.get('GIT_CONFIG_PARAMETERS')
            os.environ['GIT_CONFIG_PARAMETERS'] = "'color.ui=always' 'color.grep=always'"
            try:
                hits = checker.check_root(root)
            finally:
                if prev_cfg is None:
                    os.environ.pop('GIT_CONFIG_PARAMETERS', None)
                else:
                    os.environ['GIT_CONFIG_PARAMETERS'] = prev_cfg
            self.assertEqual(len(hits), 2, hits)
            self.assertTrue(any('NestedBad: BaseView -> NSView' in h for h in hits), hits)
            self.assertTrue(any('SymBad: NSView' in h for h in hits), hits)


if __name__ == "__main__":
    unittest.main()
