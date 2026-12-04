#!/usr/bin/env python3
"""scripts/fuzz/macos-matrix/rfb.py: a chord spec becomes the keys the VNC client presses."""
from __future__ import annotations

import importlib.util
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
RFB = ROOT / "scripts/fuzz/macos-matrix/rfb.py"
spec = importlib.util.spec_from_file_location("macos_matrix_rfb", RFB)
rfb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rfb)


class ParseChord(unittest.TestCase):
    def test_a_named_key_is_one_key_not_its_letters(self) -> None:
        # Read letter by letter, "return" typed "retun" into the focused field and no palette step ran.
        for name in ("return", "esc", "tab", "down", "space", "backspace", "f5", "Return"):
            self.assertEqual(rfb.parse_chord(name), [name.lower()], name)

    def test_chords_and_glyphs(self) -> None:
        self.assertEqual(rfb.parse_chord("cmd+shift+p"), ["cmd", "shift", "p"])
        self.assertEqual(rfb.parse_chord("⇧⌘D"), ["shift", "cmd", "d"])
        self.assertEqual(rfb.parse_chord("⌘↩"), ["cmd", "return"])
        self.assertEqual(rfb.parse_chord("d"), ["d"])
        self.assertEqual(rfb.parse_chord("+"), ["+"])

    def test_every_tour_key_maps_to_keysyms(self) -> None:
        # Each name the tours press resolves to exactly one keysym per key.
        for spec_ in ("return", "esc", "down", "cmd+f", "cmd+shift+p", "opt+cmd+="):
            names = rfb.parse_chord(spec_)
            syms = [rfb.KEYSYM.get(n, ord(n) if len(n) == 1 else None) for n in names]
            self.assertNotIn(None, syms, spec_)


if __name__ == "__main__":
    unittest.main()
