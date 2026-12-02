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


if __name__ == "__main__":
    unittest.main()
