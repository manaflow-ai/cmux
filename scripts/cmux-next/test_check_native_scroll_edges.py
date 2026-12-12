#!/usr/bin/env python3
"""Tests for check-native-scroll-edges.py: each hand-drawn top or bottom scroll edge that cmux NEXT shipped
before 2026-12-05 fails, the system's edge passes, and the baseline only shrinks."""
from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location("native_scroll_edges", Path(__file__).with_name("check-native-scroll-edges.py"))
edges = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(edges)

IOS = "cmux-next-ios/CmuxMobileKit/Sources/Feature/"
MAC = "Packages/macOS/CmuxNext/Sources/Feature/"


class NativeScrollEdges(unittest.TestCase):
    def check(self, files: dict[str, str], baseline: str = "", strict: bool = False) -> list[str]:
        root = Path(tempfile.mkdtemp())
        for rel, text in files.items():
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(text)
        if baseline:
            (root / edges.BASELINE).parent.mkdir(parents=True, exist_ok=True)
            (root / edges.BASELINE).write_text(baseline)
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        return edges.check(root, strict=strict)

    def rules(self, files: dict[str, str], baseline: str = "") -> list[str]:
        return sorted({failure.split(": ")[1] for failure in self.check(files, baseline) if not failure.startswith(edges.BASELINE)})

    # The shapes removed on 2026-12-05.

    def test_a_wash_view_under_a_header_fails(self):
        # ConversationTopEdgeFade: Messages' measured wash, drawn over the transcript.
        self.assertIn("fade-type", self.rules({IOS + "Header.swift": (
            "final class ConversationTopEdgeFade: UIView {\n"
            "    private let gradient = CAGradientLayer()\n}\n")}))

    def test_a_status_scrim_that_follows_the_scroll_fails(self):
        # The terminal's iOS 26 status scrim and its 24 pt bottom fade.
        self.assertEqual(self.rules({IOS + "Terminal.swift": (
            "private let statusScrim = GradientView()\n"
            "func scrolled() { if scrollView.contentOffset.y > 0 {} }\n"
            "final class GradientView: UIView { override class var layerClass: AnyClass { CAGradientLayer.self } }\n")}),
            ["fade-type", "scroll-gradient"])

    def test_hiding_the_native_edge_beside_a_drawn_one_fails(self):
        # The agent chat's dock: the system's bottom edge off, a gradient view in its place.
        self.assertIn("hidden-native", self.rules({IOS + "Dock.swift": (
            "scrollView.bottomEdgeEffect.isHidden = true\n"
            "let layer = CAGradientLayer()\n")}))

    def test_a_vertical_mask_on_a_scroll_view_fails(self):
        # The voice call's captions.
        self.assertEqual(self.rules({IOS + "Call.swift": (
            "ScrollView { Text(\"x\") }\n"
            "    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.1)],\n"
            "                         startPoint: .top, endPoint: .bottom))\n")}), ["scroll-mask"])

    def test_a_material_strip_in_a_safe_area_inset_fails(self):
        # The artifacts chips and the diff's sticky header (its backing in a helper).
        self.assertEqual(self.rules({IOS + "Diff.swift": (
            "list.safeAreaInset(edge: .top, spacing: 0) { header }\n"
            "var header: some View { Text(\"a\").background(.bar) }\n")}), ["material-strip"])

    def test_a_new_scroll_view_behind_the_mac_mask_fails(self):
        self.assertEqual(self.rules({MAC + "List.swift": "lazy var host = ScrollEdgeFadeView(scrollView: list)\n"}),
                         ["fade-use"])

    # The system's edge.

    def test_the_native_edges_pass(self):
        self.assertEqual(self.check({
            IOS + "Native.swift": (
                "scrollView.topEdgeEffect.style = .soft\n"
                "scrollView.bottomEdgeEffect.isHidden = !under\n"
                "let shelf = TopBarEdgeShelf(edge: .bottom)\n"
                "func scrolled() { _ = scrollView.contentOffset }\n"),
            IOS + "Bars.swift": (
                "ScrollView { Text(\"x\") }\n"
                "    .safeAreaBar(edge: .top, spacing: 0) { chips }\n"
                "    .scrollEdgeEffectStyle(.soft, for: .vertical)\n"),
        }), [])

    def test_comments_and_tests_are_ignored(self):
        self.assertEqual(self.check({
            IOS + "Notes.swift": "// was ConversationTopEdgeFade: a CAGradientLayer over the transcript\nlet x = 1\n",
            "cmux-next-ios/UITests/EdgeUITests.swift": "final class BottomEdgeFadeProbe {}\n",
        }), [])

    def test_a_horizontal_mask_is_not_a_vertical_edge(self):
        self.assertEqual(self.check({IOS + "Chips.swift": (
            "ScrollView(.horizontal) { chips }\n"
            "    .mask { LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing) }\n")}), [])

    # The baseline.

    def test_a_reviewed_row_passes_and_a_stale_one_fails(self):
        row = f"{MAC}Fade.swift\tfade-type\t1\ttab strip ends, horizontal\n"
        files = {MAC + "Fade.swift": "final class TabEdgeFade {}\n"}
        self.assertEqual(self.check(files, row), [])
        stale = self.check({MAC + "Fade.swift": "final class Tab {}\n"}, row)
        self.assertEqual(len(stale), 1)
        self.assertIn("delete the row", stale[0])

    def test_a_listed_file_cannot_add_another_fake_under_its_rule(self):
        # The review of #PR: keyed by path and rule alone, a listed file could bring back any fake of that rule.
        row = f"{IOS}Grid.swift\tscroll-gradient\t1\tthe grid's background\n"
        one = "func f() { _ = s.contentOffset }\nlet bg = LinearGradient(colors: [], startPoint: .top, endPoint: .bottom)\n"
        self.assertEqual(self.check({IOS + "Grid.swift": one}, row), [])
        two = one + "let fade = LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)\n"
        self.assertEqual(self.rules({IOS + "Grid.swift": two}, row), ["scroll-gradient"])

    def test_a_row_for_a_file_not_in_the_tree_is_judged_only_when_strict(self):
        # The pre-push gate's trees hold only changed files; CI's whole tree runs --strict.
        row = f"{MAC}Gone.swift\tfade-type\t1\tgone\n"
        files = {MAC + "Other.swift": "let x = 1\n"}
        self.assertEqual(self.check(files, row), [])
        self.assertEqual(len(self.check(files, row, strict=True)), 1)

    def test_other_spellings_of_a_fake_fail(self):
        self.assertEqual(self.rules({IOS + "A.swift": "list.safeAreaInset(edge: .bottom) { bar }\n"
                                                      "var bar: some View { Text(\"a\").background { Rectangle().fill(.bar) } }\n"}),
                         ["material-strip"])
        self.assertEqual(self.rules({IOS + "B.swift": "func f() { _ = s.contentOffset }\n"
                                                      "let s = Rectangle().fill(.linearGradient(colors: [], startPoint: .top, endPoint: .bottom))\n"}),
                         ["scroll-gradient"])
        self.assertEqual(self.rules({MAC + "C.swift": "var body: some View { content.scrollEdgeFade() }\n"}), ["fade-use"])

    def test_the_tree_is_clean(self):
        root = Path(__file__).resolve().parents[2]
        self.assertEqual(edges.check(root), [])


if __name__ == "__main__":
    unittest.main()
