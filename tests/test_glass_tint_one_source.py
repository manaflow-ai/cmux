#!/usr/bin/env python3
"""The glass tint of a colored workspace row, tab and screen comes from one painter.

Lawrence 2026-12-05: "we need same glass tint for individual tabs + screens, same code as workspaces tint". The
painter is `GlassTint` in Packages/macOS/CmuxNext/Sources/CmuxNextDesign/GroupColor+Glass.swift: its stops, its
strength and its state steps. Before it, the vertical tab list carried its own copy of the stops. This test refuses
a Swift source that
- holds the wash's recipe (the 0.45 white blend of the lit edge, or the old `GroupColor.glassAlpha`,
  `GroupColor.glassStep`, `GroupColor.paintGlass` helpers) anywhere but the painter, or
- takes a color's glass tint (`.glassColor`, `glassRGB(tokens:)`) and does not paint it with `GlassTint`.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Packages/macOS/CmuxNext/Sources"
PAINTER = "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/GroupColor+Glass.swift"
RECIPE = (
    # The lit edge: the tint blended 0.45 toward white (`.white` or `NSColor.white`). Other white blends (a button's
    # highlight) are not the wash; a copy with another fraction is a different look, which review catches.
    re.compile(r"blended\(withFraction:\s*0\.45,\s*of:\s*(?:NSColor)?\.white\)"),
    re.compile(r"\bGroupColor\.(glassAlpha|glassStep|paintGlass)\b"),
)
TAKES_TINT = re.compile(r"\.glassColor\b|\bglassRGB\(tokens:")
# `GlassTint.middle` paints nothing (a badge ring's color): it does not count as painting the tint.
PAINTS = re.compile(r"\bGlassTint\.(paint|draw)\(")


STRING = re.compile(r'"(?:[^"\\\n]|\\.)*"')
BLOCK = re.compile(r"/\*.*?\*/", re.DOTALL)


def code(text: str) -> str:
    """The source without its comments and string literals (a comment may name the painter's parts; a `//` in a
    string is not a comment). A block comment keeps its line breaks, so line numbers stay true."""
    text = STRING.sub('""', text)
    text = BLOCK.sub(lambda m: "\n" * m.group(0).count("\n"), text)
    return "\n".join(line.split("//", 1)[0] for line in text.splitlines())


def findings(files: dict[str, str]) -> list[str]:
    found = []
    for path, text in sorted(files.items()):
        if path == PAINTER:
            continue
        body = code(text)
        for recipe in RECIPE:
            for match in recipe.finditer(body):
                line = body.count("\n", 0, match.start()) + 1
                found.append(f"{path}:{line}: builds the glass wash itself ({match.group(0)}); call GlassTint")
        if TAKES_TINT.search(body) and not PAINTS.search(body):
            found.append(f"{path}: takes a color's glass tint but does not paint it with GlassTint.paint or "
                         "GlassTint.draw")
    return found


def tree() -> dict[str, str]:
    return {str(path.relative_to(ROOT)): path.read_text(encoding="utf-8") for path in SOURCES.rglob("*.swift")}


class OneGlassPainter(unittest.TestCase):
    def test_every_source_draws_the_glass_tint_through_the_one_painter(self):
        self.assertEqual(findings(tree()), [])

    def test_the_tab_strip_the_vertical_tab_list_and_the_workspace_row_all_call_it(self):
        files = tree()
        for path in ("Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabCell+Glass.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Vertical/VerticalTabListView+Glass.swift",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceRowView+Color.swift"):
            self.assertRegex(code(files[path]), PAINTS, path)

    def test_a_copied_recipe_is_refused(self):
        copy = 'let lit = color.blended(withFraction: 0.45, of: .white) ?? color\nlet a = GroupColor.glassAlpha * 2\n'
        found = findings({"Packages/macOS/CmuxNext/Sources/CmuxNextX/NewSurface.swift": copy})
        self.assertEqual(len(found), 2, found)
        self.assertIn("NewSurface.swift:1: builds the glass wash itself", found[0])

    def test_a_surface_that_paints_the_tint_its_own_way_is_refused(self):
        own = "let c = token.glassColor\nc.withAlphaComponent(0.2).setFill()\n"
        found = findings({"Packages/macOS/CmuxNext/Sources/CmuxNextX/NewSurface.swift": own})
        self.assertEqual(len(found), 1, found)
        self.assertIn("does not paint it with GlassTint", found[0])
        ok = own + "GlassTint.draw(color: c, alpha: a, in: rect, radius: 4, flipped: true)\n"
        self.assertEqual(findings({"Packages/macOS/CmuxNext/Sources/CmuxNextX/NewSurface.swift": ok}), [])

    def test_a_comment_naming_the_parts_is_not_a_copy(self):
        note = ("// the lit edge is blended(withFraction: 0.45, of: .white), see GroupColor.paintGlass\n"
                "/* or GroupColor.glassAlpha,\n   in a block */\n")
        self.assertEqual(findings({"Packages/macOS/CmuxNext/Sources/CmuxNextX/Note.swift": note}), [])

    def test_a_copy_after_a_url_or_in_another_spelling_is_refused(self):
        copy = ('let u = URL(string: "https://x")!; let lit = c.blended(withFraction: 0.45, of: NSColor.white)\n'
                "/* a note */ let a = GroupColor.glassStep\n")
        found = findings({"Packages/macOS/CmuxNext/Sources/CmuxNextX/NewSurface.swift": copy})
        self.assertEqual(len(found), 2, found)
        self.assertIn("NewSurface.swift:2:", found[1])

    def test_a_badge_ring_color_alone_does_not_count_as_painting(self):
        own = "let c = token.glassColor\nlet ring = GlassTint.middle(over: g, color: c, alpha: a)\nc.setFill()\n"
        found = findings({"Packages/macOS/CmuxNext/Sources/CmuxNextX/NewSurface.swift": own})
        self.assertEqual(len(found), 1, found)


if __name__ == "__main__":
    unittest.main()
