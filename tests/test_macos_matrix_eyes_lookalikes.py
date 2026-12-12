"""The macOS matrix's screen reader matches text OCR spelled with Cyrillic or Greek lookalikes."""

import os
import sys
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "fuzz", "macos-matrix")
sys.path.insert(0, ROOT)
sys.path.insert(0, os.path.join(ROOT, "onboarding"))

from eyes import LOOKALIKES, Eyes, latin  # noqa: E402


def line(text):
    return {"text": text, "x": 0, "y": 0, "w": 10 * len(text), "h": 20}


class LookalikeTests(unittest.TestCase):
    def test_the_macos_14_misread_heading_matches_the_title(self):
        # Run 47451759537, both macOS 14 legs: the page drew, OCR read its heading like this.
        eyes = Eyes.__new__(Eyes)
        self.assertIsNotNone(eyes.find("cmux-matrix-page", [line("стиx-matrix-page")]))
        self.assertIsNotNone(eyes.find("cmux-matrix-page", [line("стux-matrix-page")]))

    def test_other_text_still_does_not_match(self):
        eyes = Eyes.__new__(Eyes)
        self.assertIsNone(eyes.find("cmux-matrix-page", [line("about:blank")]))

    def test_folding_keeps_one_character_for_one(self):
        text = "стиx-matrix-page"
        self.assertEqual(len(latin(text)), len(text))
        self.assertEqual(latin(text), "cmux-matrix-page")
        self.assertTrue(all(len(chr(v)) == 1 for v in LOOKALIKES.values()))

    def test_center_finds_a_word_written_in_lookalikes(self):
        x, _ = Eyes.center(line("open стиx now"), "cmux")
        self.assertEqual(x, 5 * 10 + 20)


if __name__ == "__main__":
    unittest.main()
