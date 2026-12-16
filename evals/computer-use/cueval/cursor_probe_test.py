# SPDX-License-Identifier: MIT
import struct
import sys
import unittest
import zlib
from pathlib import Path

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import cursor_probe as cp
from cueval.multi_agent import thrash_of


def _paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if pa <= pb and pa <= pc else b if pb <= pc else c


def png(w, h, pixel, ch=4):
    """An RGBA (or RGB) PNG; row y uses filter y % 5, so the decoder meets every filter."""
    raw, prev = b"", bytes(w * ch)
    for y in range(h):
        line = b"".join(bytes(pixel(x, y)[:ch]) for x in range(w))
        f = y % 5
        out = bytearray()
        for i, v in enumerate(line):
            a = line[i - ch] if i >= ch else 0
            b, c = prev[i], prev[i - ch] if i >= ch else 0
            pred = (0, a, b, (a + b) >> 1, _paeth(a, b, c))[f]
            out.append((v - pred) & 0xFF)
        raw += bytes([f]) + bytes(out)
        prev = line

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    ctype = 6 if ch == 4 else 2
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, ctype, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


BG = lambda x, y: (236, 236, 236, 255)  # noqa: E731
GRAD = lambda x, y: ((x * 7) % 256, (y * 13) % 256, (x + y) % 256, 255)  # noqa: E731


def with_kite(base, at=(40, 40)):
    def px(x, y):
        dx, dy = x - at[0], y - at[1]
        return (40, 110, 230, 255) if 0 <= dx <= 14 and 0 <= dy <= 20 and dx <= dy else base(x, y)
    return px


class CursorProbeTest(unittest.TestCase):
    def test_decoder_reads_every_filter_rgb_and_rgba(self):
        for ch in (3, 4):
            w, h, got_ch, rows = cp.decode_png(png(23, 11, GRAD, ch))
            self.assertEqual((w, h, got_ch), (23, 11, ch))
            for y in range(h):
                for x in range(w):
                    i = (y * w + x) * ch
                    self.assertEqual(tuple(rows[i:i + 3]), GRAD(x, y)[:3])

    def test_a_kite_drawn_at_the_point_is_found_there(self):
        k = cp.kite_pixels(png(80, 80, BG), png(80, 80, with_kite(BG)))
        self.assertGreaterEqual(k["kite_px"], cp.MIN_KITE_PIXELS)
        cx, cy = k["centroid"]
        self.assertTrue(0.5 <= cx <= 0.65 and 0.55 <= cy <= 0.75, k)

    def test_no_change_or_a_grey_change_is_no_kite(self):
        self.assertEqual(cp.kite_pixels(png(40, 40, BG), png(40, 40, BG))["kite_px"], 0)
        grey = cp.kite_pixels(png(40, 40, BG), png(40, 40, lambda x, y: (120, 120, 120, 255)))
        self.assertEqual((grey["kite_px"], grey["changed_px"]), (0, 1600))
        self.assertIsNone(grey["centroid"])

    def test_a_kite_already_there_before_is_not_counted(self):
        both = png(80, 80, with_kite(BG))
        self.assertEqual(cp.kite_pixels(both, both)["kite_px"], 0)

    def test_sizes_must_match(self):
        with self.assertRaises(ValueError):
            cp.kite_pixels(png(10, 10, BG), png(11, 10, BG))

    def glide_frames(self, at):
        return [png(260, 60, with_kite(BG, (x, 20)) if x is not None else BG) for x in at]

    def test_a_glide_shows_the_kite_between_the_ends_and_ends_at_the_target(self):
        base = png(260, 60, with_kite(BG, (20, 20)))
        g = cp.glide(base, self.glide_frames([20, 70, 140, 210, 220, 220]), 20 / 260, 220 / 260, 30 / 260)
        self.assertEqual((g["between"], g["backward"], g["ends_at_target"]), (2, 0, True), g)

    def test_a_jump_or_a_cursor_that_never_arrives_fails(self):
        base = png(260, 60, with_kite(BG, (20, 20)))
        jump = cp.glide(base, self.glide_frames([20, 20, 220, 220]), 20 / 260, 220 / 260, 30 / 260)
        self.assertEqual((jump["between"], jump["ends_at_target"]), (0, True), jump)
        stuck = cp.glide(base, self.glide_frames([20, 20, 20]), 20 / 260, 220 / 260, 30 / 260)
        self.assertEqual((stuck["kite_frames"], stuck["ends_at_target"]), (0, False), stuck)
        back = cp.glide(base, self.glide_frames([150, 60, 220]), 20 / 260, 220 / 260, 30 / 260)
        self.assertEqual(back["backward"], 1, back)


class ThrashTest(unittest.TestCase):
    def test_thrash_sums_every_fight(self):
        quiet = thrash_of({"focus_lost": 0, "pointer_drift": 0}, [{"app": "Person"}], [], [{"is_error": False}])
        self.assertEqual(quiet["thrash"], 0)
        loud = thrash_of({"focus_lost": 1, "pointer_drift": 3}, [{"app": "P"}, {"app": "Form"}, {"app": "P"}],
                         [{"holder": "A"}], [{"is_error": True}])
        self.assertEqual((loud["front_changes"], loud["thrash"]), (2, 6))
        self.assertEqual(thrash_of({}, None, [], [])["thrash"], 0)


if __name__ == "__main__":
    unittest.main()
