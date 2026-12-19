#!/usr/bin/env python3
"""A look's light and dark shots must show two themes (scripts/cmux-next/hot-verify.py verify_theme,
theme_frames_differ).

cmux#81349's look (step 5e1bf3147760b8fa1a33d492, 2026-12-13) posted after/dark.png and after/light.png as the same
bytes: the dark shot rendered light, because release NIGHTLY serves no debug.appearance and nothing checked that
the theme took. #82172's capture d70b8ac6 showed why: appearance.theme stores a light/dark pair, so only
appearance.mode switches the window. Now the engine pins appearance.mode, reads the mode and the theme's slot back,
and refuses a light/dark pair with the same pixels, both as LookError theme-not-applied (cmuxterm-hq docs/handbook/look-shows-nothing-new.md).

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


class Copy:
    """A copy's settings as the rpc sees them: settings.set stores as cmux-config does (theme_sides.rs: one name of
    a known side fills its slot of a `light:..,dark:..` pair), settings.get reads back as the socket answers."""

    def __init__(self, *, pairs=True, has_mode=True, readable=True, stored=None):
        self.pairs, self.has_mode, self.readable = pairs, has_mode, readable
        self.values = {"appearance.mode": "system", "appearance.theme": stored}
        self.calls = []

    def rpc(self, sock, method, params=None, timeout=0):
        self.calls.append((method, (params or {}).get("path"), (params or {}).get("value")))
        if method == "debug.appearance":
            return {"error": {"code": "method_not_found"}}
        path = params["path"]
        if method == "settings.set":
            if path == "appearance.mode" and not self.has_mode:
                return {"error": {"code": "invalid_params", "message": "unknown setting appearance.mode"}}
            value = params["value"]
            if path == "appearance.theme" and self.pairs:
                slots = hv.theme_slots(self.values[path]) or {"light": "Default Light", "dark": "Default Dark"}
                slots["light" if value.endswith("Light") else "dark"] = value
                value = f"light:{slots['light']},dark:{slots['dark']}"
            self.values[path] = value
            return {"ok": True}
        if not self.readable:
            return {"error": {"code": "method_not_found"}}
        return {"value": self.values[path]}

    def settings_set(self, call, path, value, **_):
        return call("settings.set", {"path": path, "value": value})


def copy_of(test, copy):
    for patch in (mock.patch.object(hv, "rpc", side_effect=copy.rpc),
                  mock.patch.object(hv.control_settings, "settings_set", side_effect=copy.settings_set),
                  mock.patch.object(hv, "log", lambda message: None)):
        patch.start()
        test.addCleanup(patch.stop)
    return copy


class Repaint:
    def __init__(self):
        self.waits = []

    def wait(self, what, seconds, changed=False):
        self.waits.append((what, changed))

    def saw(self, path):
        pass


class ThemeApplied(unittest.TestCase):
    def test_set_theme_pins_the_mode_and_reads_the_pair_back(self):
        copy = copy_of(self, Copy())
        for mode in ("light", "dark"):
            self.assertEqual(hv.set_theme("/sock", mode), [])
            self.assertEqual(copy.values["appearance.mode"], mode)
        self.assertEqual(hv.theme_slots(copy.values["appearance.theme"]),
                         {"light": hv.THEMES["light"], "dark": hv.THEMES["dark"]})
        self.assertIn(("settings.set", "appearance.mode", "dark"), copy.calls)

    def test_a_mode_that_reads_back_otherwise_is_refused_by_name(self):
        copy = copy_of(self, Copy())
        real = copy.rpc

        def stuck(sock, method, params=None, timeout=0):
            if method == "settings.set" and params["path"] == "appearance.mode":
                return {"ok": True}  # answered ok, never stored
            return real(sock, method, params, timeout)
        hv.rpc.side_effect = stuck
        with self.assertRaises(hv.LookError) as refused:
            hv.set_theme("/sock", "dark")
        self.assertIn("theme-not-applied: set appearance.mode for dark to 'dark', but settings.get reads 'system'",
                      str(refused.exception))

    def test_a_slot_that_reads_back_otherwise_is_refused_by_name(self):
        copy = copy_of(self, Copy())
        copy.values["appearance.theme"] = f"light:{hv.THEMES['light']},dark:Solarized"
        copy.values["appearance.mode"] = "dark"
        with self.assertRaises(hv.LookError) as refused:
            hv.verify_theme("/sock", "dark")
        self.assertIn("theme-not-applied: set appearance.theme for dark", str(refused.exception))
        copy.values["appearance.mode"] = "light"
        self.assertEqual(hv.verify_theme("/sock", "light"), [])  # the light slot holds light's theme

    def test_a_bare_stored_name_is_read_as_both_slots(self):
        self.assertEqual(hv.theme_slots("Apple System Colors"), {"light": "Apple System Colors",
                                                                 "dark": "Apple System Colors"})
        self.assertEqual(hv.theme_slots("dark:B, light:A"), {"light": "A", "dark": "B"})
        self.assertIsNone(hv.theme_slots(None))
        copy = copy_of(self, Copy(pairs=False))
        self.assertEqual(hv.set_theme("/sock", "dark"), [])
        self.assertEqual(copy.values["appearance.theme"], hv.THEMES["dark"])

    def test_a_build_without_appearance_mode_is_recorded_not_refused(self):
        copy_of(self, Copy(pairs=False, has_mode=False))
        notes = hv.set_theme("/sock", "dark")
        self.assertEqual(len(notes), 1)
        self.assertIn("appearance.mode not pinned", notes[0])

    def test_a_copy_that_cannot_read_settings_says_so(self):
        copy_of(self, Copy(readable=False))
        notes = hv.set_theme("/sock", "dark")
        self.assertEqual([note.split(" read-back skipped")[0] for note in notes],
                         ["appearance.mode", "appearance.theme"])


class ThemePair(unittest.TestCase):
    """theme_pair, the before and after stages' light and dark shots, driven with a stub copy and camera."""

    def run_pair(self, tmp, colors, *, copy=None, **kwargs):
        copy_of(self, copy or Copy())
        out = Path(tmp)
        (out / "after").mkdir(exist_ok=True)
        shots = iter(colors)
        receipt = {"errors": []}
        repaint = Repaint()
        ok = hv.theme_pair("after", out, "/sock", 1, repaint, lambda pid, path: png(path, next(shots)), receipt,
                           **kwargs)
        return ok, out / "after", receipt, repaint

    def test_two_themes_are_kept(self):
        with tempfile.TemporaryDirectory() as tmp:
            first = []
            ok, stage, receipt, repaint = self.run_pair(tmp, [(250, 250, 250), (20, 20, 20)], tolerate=True,
                                                        on_first=lambda: first.append(1))
            self.assertTrue(ok)
            self.assertTrue((stage / "light.png").exists() and (stage / "dark.png").exists())
            self.assertEqual(receipt, {"errors": []})
            self.assertEqual(first, [1])
            self.assertEqual([changed for _, changed in repaint.waits], [False, True])

    def test_one_theme_twice_after_is_removed_recorded_and_the_look_goes_on(self):
        with tempfile.TemporaryDirectory() as tmp:
            ok, stage, receipt, _ = self.run_pair(tmp, [(250, 250, 250), (250, 250, 250)], tolerate=True)
            self.assertFalse(ok)
            self.assertEqual(sorted(stage.iterdir()), [])
            self.assertEqual(len(receipt["errors"]), 1)
            self.assertIn("theme-not-applied: the after light and dark shots are the same pixels", receipt["errors"][0])

    def test_one_theme_twice_before_is_removed_and_raised(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(hv.LookError):
                self.run_pair(tmp, [(250, 250, 250), (250, 250, 250)])
            self.assertEqual(sorted((Path(tmp) / "after").iterdir()), [])

    def test_a_read_back_refusal_mid_pair_drops_the_shot_already_taken(self):
        with tempfile.TemporaryDirectory() as tmp:
            copy = Copy()
            real = copy.rpc
            copy.rpc = lambda sock, method, params=None, timeout=0: (
                {"value": "light"} if method == "settings.get" and params["path"] == "appearance.mode"
                else real(sock, method, params, timeout))
            ok, stage, receipt, _ = self.run_pair(tmp, [(250, 250, 250), (20, 20, 20)], copy=copy, tolerate=True)
            self.assertFalse(ok)
            self.assertEqual(sorted(stage.iterdir()), [])
            self.assertIn("appearance.mode for dark", receipt["errors"][0])

    def test_skipped_read_backs_go_in_the_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            ok, _, receipt, _ = self.run_pair(tmp, [(250, 250, 250), (20, 20, 20)], copy=Copy(readable=False))
            self.assertTrue(ok)
            self.assertEqual(len(receipt["theme_readback_skipped"]), 4)
            self.assertTrue(receipt["theme_readback_skipped"][0].startswith("after light: appearance.mode"))

    def test_identical_pixels_whatever_the_metadata_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            light = png(Path(tmp) / "light.png", (250, 250, 250))
            same = png(Path(tmp) / "dark.png", (250, 250, 250), text=b"other metadata, same pixels")
            with self.assertRaises(hv.LookError):
                hv.theme_frames_differ("after", light, same)
            self.assertFalse(light.exists() or same.exists())


    def test_set_theme_retries_when_first_rpc_times_out(self):
        copy = Copy()
        calls = []

        def flaky_rpc(sock, method, params=None, timeout=0):
            calls.append((method, (params or {}).get("path")))
            if method == "settings.set" and params["path"] == "appearance.theme" and calls.count(("settings.set", "appearance.theme")) == 1:
                return {"error": "timed out"}
            return copy.rpc(sock, method, params, timeout=timeout)

        with (mock.patch.object(hv, "rpc", side_effect=flaky_rpc),
              mock.patch.object(hv.control_settings.time, "sleep", lambda _: None),
              mock.patch.object(hv, "log", lambda _: None)):
            self.assertEqual(hv.set_theme("/sock", "light"), [])
        self.assertEqual(calls.count(("settings.set", "appearance.theme")), 2)
        self.assertEqual(copy.values["appearance.mode"], "light")

    def test_set_theme_timeout_does_not_fall_back_to_debug_appearance(self):
        def always_timeout(sock, method, params=None, timeout=0):
            if method == "debug.appearance":
                return {"ok": True}
            return {"error": "timed out"}

        now = [0.0]

        def fake_monotonic():
            now[0] += 30.0
            return now[0]

        with (mock.patch.object(hv, "rpc", side_effect=always_timeout),
              mock.patch.object(hv.control_settings.time, "monotonic", side_effect=fake_monotonic),
              mock.patch.object(hv.control_settings.time, "sleep", lambda _: None),
              mock.patch.object(hv, "log", lambda _: None)):
            with self.assertRaisesRegex(hv.LookError, r"settings\.set appearance\.theme: timed out"):
                hv.set_theme("/sock", "dark")


if __name__ == "__main__":
    unittest.main()
