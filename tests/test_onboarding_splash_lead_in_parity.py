#!/usr/bin/env python3
"""The Splash intro exists twice: the page plays it (SplashBezelBounceStage.tsx) and the
opening terminal plays its first part natively while the page loads (SplashIntroLeadIn.swift).
The page takes the terminal's place mid-intro, so a time, a character or a colour that
differs between the two shows as a jump on screen. This reads both sources and compares them."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PAGE = ROOT / "webviews/src/pages/onboarding/immersive/SplashBezelBounceStage.tsx"
NATIVE = ROOT / "Packages/macOS/CmuxNext/Sources/CmuxNextOnboarding/Immersive/SplashIntroLeadIn.swift"

NUMBER = r"-?\d+(?:\.\d+)?"


def resolve(expression: str, names: dict[str, float]) -> float:
    """A sum of numbers and names already read, such as `TYPE_START_AT + 1190` or `breakStartMs - 30`."""
    total = 0.0
    for sign, term in re.findall(r"([+-]?)\s*([\w.]+)", expression):
        value = float(term) if re.fullmatch(NUMBER, term) else names[term]
        total += -value if sign == "-" else value
    return total


def numbers(text: str) -> list[float]:
    return [float(value) for value in re.findall(NUMBER, text)]


def rgb_triples(text: str) -> list[tuple[float, ...]]:
    return [tuple(numbers(match)) for match in re.findall(rf"[\[(]\s*({NUMBER}\s*,\s*{NUMBER}\s*,\s*{NUMBER})\s*[\])]", text)]


def block(source: str, start: str, end: str) -> str:
    head = source.index(start)
    return source[head : source.index(end, head)]


class Page:
    def __init__(self) -> None:
        source = PAGE.read_text(encoding="utf-8")
        self.source = source
        self.command = re.search(r'const CMD_TEXT = "([^"]*)"', source).group(1)
        names: dict[str, float] = {}
        for name, expression in re.findall(r"^const ([A-Z_]+) = ([A-Z_0-9+. -]+);", source, re.M):
            try:
                names[name] = resolve(expression, names)
            except KeyError:
                continue
        self.times = names
        self.key_offsets = numbers(re.search(r"const TYPE_KEY_OFFSETS_MS = \[([^\]]*)\]", source).group(1))
        chevron = block(source, "const WELCOME_CHEVRON", "];")
        self.chevron = list(zip(re.findall(r'text: "([^"]*)"', chevron), rgb_triples(chevron)))
        wordmark = block(source, "const WELCOME_WORDMARK", "];")
        self.wordmark = list(zip(re.findall(r'ch: "([^"]*)"', wordmark), rgb_triples(wordmark)))
        subtitles = block(source, "const WELCOME_SUBS", "];")
        self.subtitles = list(zip(numbers(" ".join(re.findall(r"row: (\d+)", subtitles))), re.findall(r'text: "([^"]*)"', subtitles)))
        self.subtitle_colours = set(rgb_triples(subtitles))
        shortcuts = block(source, "const WELCOME_SHORTCUTS", "];")
        self.shortcuts = re.findall(r'key: "([^"]*)", label: "([^"]*)"', shortcuts)


class Native:
    def __init__(self) -> None:
        source = NATIVE.read_text(encoding="utf-8")
        self.source = source
        self.command = re.search(r'static let command = "([^"]*)"', source).group(1)
        names: dict[str, float] = {}
        for name, expression in re.findall(r"static let (\w+): Double = ([\w+. -]+)$", source, re.M):
            try:
                names[name] = resolve(expression, names)
            except KeyError:
                continue
        self.times = names
        self.key_offsets = numbers(re.search(r"static let typeKeyOffsetsMs: \[Double\] = \[([^\]]*)\]", source).group(1))
        chevron = block(source, "static let chevron", "\n    ]")
        self.chevron = list(zip(re.findall(r'\("([^"]*)"', chevron), rgb_triples(chevron)))
        wordmark = block(source, "static let wordmark:", "\n    ]")
        self.wordmark = list(zip(re.findall(r'\("([^"]*)"', wordmark), rgb_triples(wordmark)))
        subtitles = block(source, "static let subtitles", "\n    ]")
        self.subtitles = [(float(row), text) for row, text in re.findall(r'\((\d+), "([^"]*)"\)', subtitles)]
        shortcuts = block(source, "static let shortcuts:", "\n    ]")
        self.shortcuts = re.findall(r'\("([^"]*)", "([^"]*)"\)', shortcuts)


class SplashLeadInParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.page = Page()
        cls.native = Native()

    def test_the_command_and_its_key_times_match(self) -> None:
        self.assertEqual(self.native.command, self.page.command)
        self.assertEqual(self.native.key_offsets, self.page.key_offsets)
        self.assertEqual(len(self.native.key_offsets), len(self.native.command), "one key time per character")
        self.assertEqual(self.native.times["typeStartMs"], self.page.times["TYPE_START_AT"])

    def test_return_and_print_times_match(self) -> None:
        self.assertEqual(self.native.times["returnAtMs"], self.page.times["RETURN_AT"])
        self.assertEqual(self.native.times["printStartMs"], self.page.times["PRINT_START_AT"])

    def test_the_page_takes_over_while_the_banner_stands_still(self) -> None:
        native, page = self.native.times, self.page.times
        show_at = native["pageShowAtMs"]
        last_row = 9 + len(self.page.shortcuts) - 1
        printed = page["PRINT_START_AT"] + last_row * native["printRowStaggerMs"] + native["printRowFadeMs"]
        self.assertGreaterEqual(show_at, printed, "every banner line is printed")
        self.assertGreaterEqual(show_at, native["postPromptAtMs"] + native["postPromptFadeMs"], "the waiting prompt is up")
        self.assertLess(show_at, page["JOIN_HOLD_AT"])

    def test_a_late_page_waits_before_the_text_breaks_apart(self) -> None:
        self.assertEqual(self.native.times["breakStartMs"], self.page.times["BREAK_STARTED_AT"])
        self.assertEqual(self.native.times["pageHoldAtMs"], self.page.times["JOIN_HOLD_AT"])
        self.assertLess(self.page.times["JOIN_HOLD_AT"], self.page.times["BREAK_STARTED_AT"])

    def page_has(self, pattern: str, count: int) -> None:
        found = len(re.findall(pattern, self.page.source))
        self.assertEqual(found, count, f"the page has {found} of {pattern!r}, not {count}")

    def test_the_fades_and_the_cursor_turns_match(self) -> None:
        native = self.native.times
        number = lambda value: re.escape(f"{value:g}")
        # The prompt's fade, each banner line's place in the print and its fade.
        self.page_has(rf"clamp01\(t / {number(native['promptFadeMs'])}\)", 1)
        self.page_has(rf"p\.printRow \* {number(native['printRowStaggerMs'])}\) / {number(native['printRowFadeMs'])}\)", 1)
        # The cursor before the typing: dark from the first time, lit from the second, dark from the third.
        flips = numbers(re.search(r"static let cursorFlipsMs: \[Double\] = \[([^\]]*)\]", self.native.source).group(1))
        self.assertEqual(len(flips), 3)
        first, second, third = (number(flip) for flip in flips)
        self.page_has(rf"t < {first} \|\| \(t >= {second} && t < {third}\)", 2)
        # The waiting prompt: its start after the print, its fade, and its cursor's turn (the key and the draw).
        after_print = number(native["postPromptAtMs"] - native["printStartMs"])
        self.page_has(rf"\(t - \(PRINT_START_AT \+ {after_print}\)\) / {number(native['postPromptFadeMs'])}\)", 2)
        self.page_has(rf"t \+ joinHeldMs - \(PRINT_START_AT \+ {after_print}\)\) / {number(native['postCursorTurnMs'])}\) % 2 === 0", 2)

    def test_the_prompt_the_columns_and_the_other_colours_match(self) -> None:
        source = self.native.source
        prompt = re.search(r'static let prompt = "([^"]*)"', source).group(1)
        self.page_has(rf'const promptPrefixStr = "{re.escape(prompt)}";', 1)
        column = re.search(r"static let wordmarkColumn = (\d+)", source).group(1)
        self.page_has(rf"const wordmarkCol = {column};", 1)
        head_line = re.search(r"static let shortcutsHeadLine: CGFloat = ([\d.]+)", source).group(1)
        self.page_has(rf"const headY = bannerTopY \+ {re.escape(head_line)} \* lineH;", 1)
        self.page_has(r"const sy = headY \+ \(idx \+ 1\.9\) \* lineH;", 1)
        self.assertIn("line: shortcutsHeadLine + CGFloat(index) + 1.9", source)
        self.page_has(r'const headText = "  Default shortcuts";', 1)
        self.assertIn('glyphs("  Default shortcuts", from: 0, rgb: (212, 215, 222), bold: true)', source)
        self.page_has(r"headY, \[212, 215, 222\], \"shortcut\", 8, 600\)", 1)
        self.assertIn("static let promptRGB: RGB = (176, 180, 188)", source)
        self.page_has(r"promptY, \[176, 180, 188\], \"prompt\"", 1)
        self.page_has(r"sy, \[176, 180, 188\], \"shortcut\"", 1)  # a shortcut's keys take the prompt's colour
        self.assertIn('glyphs("  " + shortcut.key, from: 0, rgb: promptRGB)', source)
        self.assertIn("static let commandRGB: RGB = (224, 226, 232)", source)
        self.page_has(r"promptY, \[224, 226, 232\], \"prompt\"", 1)
        self.assertIn("glyphs(shortcut.label, from: wordmarkColumn, rgb: (118, 122, 132))", source)
        self.page_has(r"sy, \[118, 122, 132\], \"shortcut\"", 1)

    def test_the_banner_text_and_colours_match(self) -> None:
        self.assertEqual(self.native.chevron, self.page.chevron)
        self.assertEqual(len(self.native.chevron), 7)
        self.assertEqual(self.native.wordmark, self.page.wordmark)
        self.assertEqual(self.native.subtitles, self.page.subtitles)
        self.assertEqual(self.page.subtitle_colours, {(130.0, 130.0, 140.0)})
        self.assertIn("rgb: (130, 130, 140)", self.native.source)
        self.assertEqual(self.native.shortcuts, self.page.shortcuts)
        self.assertEqual(len(self.native.shortcuts), 8)


if __name__ == "__main__":
    unittest.main()
