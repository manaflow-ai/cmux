# SPDX-License-Identifier: MIT
"""Model-free checks of the eval harness's screenshot coordinate oracle."""

import struct
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

# Support both unittest discovery and direct execution by changed-test runners.
if not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from cueval.tooltier import Ctx, png_size


def header(w, h):
    return b"\x89PNG\r\n\x1a\n" + struct.pack(">I4sII", 13, b"IHDR", w, h)


class ToolTierGeometryTest(unittest.TestCase):
    def setUp(self):
        self.win = {"w": 103, "h": 77}
        self.image = header(37, 28)
        self.error = False
        state = {"window": self.win, "widgets": {"target": {"x": 20, "y": 60, "w": 8, "h": 6}}}
        env = SimpleNamespace(read_state=lambda _: state)
        ad = SimpleNamespace(find=lambda title: title,
                             screenshot=lambda _: (SimpleNamespace(is_error=self.error), self.image))
        self.ctx = Ctx(env, ad, "cmux", 0)

    def test_independent_axes(self):
        self.ctx.ensure_frame("form", "Fixture")
        x, y = self.ctx.point("form", "target")
        self.assertAlmostEqual(x, 24 * 37 / 103)
        self.assertAlmostEqual(y, 63 * 28 / 77)
        self.assertNotAlmostEqual(y, 63 * 37 / 103)

    def test_png_header_validation(self):
        self.assertEqual(png_size(header(37, 28)), (37, 28))
        for data in (None, b"", header(37, 28)[:23], header(0, 28), header(37, 0),
                     header(37, 28).replace(b"IHDR", b"IDAT")):
            with self.subTest(data=data):
                self.assertIsNone(png_size(data))

    def test_failed_capture_clears_previous_geometry(self):
        self.ctx.ensure_frame("form", "Fixture")
        self.image = None
        with self.assertRaises(ValueError):
            self.ctx.ensure_frame("form", "Fixture")
        self.assertNotIn("form", self.ctx.scale)

    def test_error_result_clears_previous_geometry(self):
        self.ctx.ensure_frame("form", "Fixture")
        self.error = True
        with self.assertRaises(ValueError):
            self.ctx.ensure_frame("form", "Fixture")
        self.assertNotIn("form", self.ctx.scale)

    def test_invalid_fixture_dimensions_clear_previous_geometry(self):
        self.ctx.ensure_frame("form", "Fixture")
        self.win["h"] = 0
        with self.assertRaises(ValueError):
            self.ctx.ensure_frame("form", "Fixture")
        self.assertNotIn("form", self.ctx.scale)


if __name__ == "__main__":
    unittest.main()
