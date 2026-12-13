#!/usr/bin/env python3
"""A look's light and dark shots must show two themes (scripts/cmux-next/hot-verify.py verify_theme,
theme_frames_differ).

cmux#81349's look (step 5e1bf3147760b8fa1a33d492, 2026-12-13) posted after/dark.png and after/light.png as the same
bytes: the dark shot rendered light, because release NIGHTLY serves no debug.appearance and nothing checked that
the theme took. Now the engine reads appearance.theme back after settings.set and refuses a light/dark pair with
the same pixels, both as LookError theme-not-applied (cmuxterm-hq docs/handbook/look-shows-nothing-new.md).

    python3 tests/test_hot_verify_theme_applied.py
"""
from __future__ import annotations

import importlib.util
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
hv = sys.modules.get('hot_verify')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
if hv is None:
    _hv_spec = importlib.util.spec_from_file_location('hot_verify', ROOT / "scripts/cmux-next/hot-verify.py")
    hv = importlib.util.module_from_spec(_hv_spec)
    sys.modules['hot_verify'] = hv
    _hv_spec.loader.exec_module(hv)


def png(path: Path, rgb: tuple, text: bytes = b"") -> Path:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    raw = b"".join(b"\x00" + bytes(rgb) * 2 for _ in range(2))
    meta = chunk(b"tEXt", b"Comment\x00" + text) if text else b""
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)) + meta
                     + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    return path


class ThemeApplied(unittest.TestCase):
    def test_a_theme_that_reads_back_otherwise_is_refused_by_name(self):
        answers = {"settings.get": {"value": hv.THEMES["light"]}}
        with mock.patch.object(hv, "rpc", side_effect=lambda sock, method, params=None, timeout=0: answers[method]):
            with self.assertRaises(hv.LookError) as refused:
                hv.verify_theme("/sock", "dark")
            self.assertIn("theme-not-applied", str(refused.exception))
            self.assertIn(repr(hv.THEMES["light"]), str(refused.exception))
            hv.verify_theme("/sock", "light")  # it took

    def test_a_copy_that_cannot_read_settings_is_left_to_the_pixels(self):
        for answer in ({"error": {"code": "method_not_found"}}, {}, "text"):
            with mock.patch.object(hv, "rpc", return_value=answer):
                hv.verify_theme("/sock", "dark")

    def test_set_theme_reads_the_theme_back(self):
        calls = []

        def rpc(sock, method, params=None, timeout=0):
            calls.append(method)
            if method == "settings.get":
                return {"value": hv.THEMES["light"]}
            return {"ok": True}
        with mock.patch.object(hv, "rpc", side_effect=rpc), \
                mock.patch.object(hv.control_settings, "settings_set", return_value={"ok": True}):
            with self.assertRaises(hv.LookError):
                hv.set_theme("/sock", "dark")
        self.assertEqual(calls[-1], "settings.get")

    def test_identical_light_and_dark_pixels_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            light = png(Path(tmp) / "light.png", (250, 250, 250))
            same = png(Path(tmp) / "dark.png", (250, 250, 250), text=b"other metadata, same pixels")
            with self.assertRaises(hv.LookError) as refused:
                hv.theme_frames_differ("after", light, same)
            self.assertIn("theme-not-applied: the after light and dark shots are the same pixels", str(refused.exception))
            self.assertFalse(light.exists() or same.exists(), "a pair showing one theme twice stayed to be posted")
            light = png(Path(tmp) / "light.png", (250, 250, 250))
            dark = png(Path(tmp) / "dark.png", (20, 20, 20))
            hv.theme_frames_differ("after", light, dark)

    def test_both_stages_check_their_pair(self):
        import inspect
        source = inspect.getsource(hv.look)
        self.assertIn('theme_frames_differ("before"', source)
        self.assertIn('theme_frames_differ("after"', source)
        # A before pair refused as one theme twice is dropped, not posted as NIGHTLY's before.
        self.assertIn('(out / "before" / f"{mode}.png").unlink(missing_ok=True)', source)
        # An after pair refused the same way is dropped too, so the look is never looked on it, and the steps run.
        self.assertIn('(out / "after" / f"{mode}.png").unlink(missing_ok=True)', source)
        after = source[source.index('with phases("after")'):source.index('with phases("steps")')]
        self.assertIn('startswith("theme-not-applied")', after)


if __name__ == "__main__":
    unittest.main()
