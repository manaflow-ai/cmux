#!/usr/bin/env python3
"""A Settings look's record (cmux/scripts/ci/ui_proof_verdict.py build_record, surface_problem): never a silent
pending. Leo, 2026-12-15, on cutting the gate's noise: cmux#83006, #83948 and #84001 each had their look open
Settings on General, shoot the same pixels before and after, and post nothing, so cmux/ui-proof sat pending for hours.
The look side (hot-verify.py settings_route, ui_routes.settings_surface) lives in manaflow-ai/cmux.

    python3 -I cmux/tests/test_ci_ui_proof_surface.py
"""

from __future__ import annotations

import json
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ui_proof_verdict as u  # noqa: E402

HEAD = "a" * 40


def png(width: int, height: int, shade: int) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    rows = b"".join(b"\x00" + bytes([shade, shade, shade]) * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def frames(out: Path, after_same: bool = False) -> None:
    for stage, light, dark in (("before", 220, 20), ("after", 255, 55)):
        (out / stage).mkdir(exist_ok=True)
        for mode, shade in (("light", light), ("dark", dark)):
            if stage == "after" and after_same:
                shade = {"light": 220, "dark": 20}[mode]
            (out / stage / f"{mode}.png").write_bytes(png(8, 8, shade))


SURFACE = {"category": "terminal", "title": "Terminal", "setting": "terminal.cursorStyle", "row": "Cursor Style",
           "name": "Settings > Terminal"}


class SettingsSurfaceRecordTest(unittest.TestCase):
    def setUp(self) -> None:
        # chief_only reads the `cmux ui goto` routes (ui_routes, manaflow-ai/cmux): not this check's subject.
        patcher = mock.patch.object(u, "chief_only", lambda _receipt: None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def look(self, out: Path, route: dict, after_same: bool = False) -> dict:
        frames(out, after_same)
        (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, "errors": [], "route": route}))
        return u.build_record(out, repo="o/r", pr=7, head=HEAD)

    def test_a_settings_page_no_one_could_name_fails_loudly_not_pending(self) -> None:
        why = ("UI look could not run: could not reach the Settings page this change draws (none of Glow.tsx names a "
               "setting key or a Settings page); next step: add click-through steps (state64) or `Visual: none (WHY)`")
        with tempfile.TemporaryDirectory() as d:
            rec = self.look(Path(d), {"id": "settings", "arrived": False, "surface": {
                "name": "the Settings page this change draws"}, "unreached": why})
            self.assertEqual(rec["verdict"], "fail")
            self.assertTrue(rec["runs"][0]["note"].startswith("UI look could not run: could not reach "), rec)
            self.assertIn("fail: UI look could not run: could not reach", u.summary(rec).splitlines()[0])

    def test_a_settings_page_the_look_did_not_get_to_fails_with_the_step(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            rec = self.look(Path(d), {"id": "settings/terminal", "arrived": False, "surface": SURFACE,
                                      "note": "before: settings.open failed: no such setting"})
            self.assertEqual(rec["verdict"], "fail")
            self.assertIn("could not reach Settings > Terminal (before: settings.open failed", rec["runs"][0]["note"])

    def test_a_shot_that_does_not_show_the_pages_row_fails(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            (out / "text.json").write_text(json.dumps({"after/light.png": {"text": ["General", "Language"]}}))
            rec = self.look(out, {"id": "settings/terminal", "arrived": True, "surface": SURFACE})
            self.assertIn("after/light.png does not show its row 'Cursor Style'", rec["runs"][0]["note"])
            (out / "text.json").write_text(json.dumps({"after/light.png": {"text": ["Terminal", "Cursor Style"]}}))
            rec = self.look(out, {"id": "settings/terminal", "arrived": True, "surface": SURFACE})
            self.assertEqual(rec["verdict"], "pass")

    def test_the_same_pixels_on_the_right_page_is_a_posted_not_visible_failure(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            rec = self.look(Path(d), {"id": "settings/terminal", "arrived": True, "surface": SURFACE}, after_same=True)
            self.assertEqual(rec["verdict"], "fail")
            self.assertIn("the change is not visible on Settings > Terminal: before and after are the same pixels",
                          rec["runs"][0]["note"])

    def test_step_shots_are_diffed_against_the_same_step_on_nightly(self) -> None:
        # 2026-12-15 (cmux#83006 steps 9ff68901, bac95600, de822fc1): the click-through left the window on another
        # screen, the theme pairs matched, and the look read "no change" while steps/appearance-theme.png showed the
        # new tiles. hot-verify.py look now runs the steps on both copies: a step shot is diffed against
        # before/steps/ of the same name.
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            frames(out, after_same=True)
            (out / "before" / "steps").mkdir()
            (out / "steps").mkdir()
            (out / "before" / "steps" / "appearance-theme.png").write_bytes(png(8, 8, 40))
            (out / "steps" / "appearance-theme.png").write_bytes(png(8, 8, 200))
            (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]}, "errors": []}))
            rec = u.build_record(out, repo="o/r", pr=83006, head=HEAD)
            caps = {c["name"]: c["verdict"] for c in rec["captures"]}
            self.assertEqual(caps, {"after/dark.png": "same", "after/light.png": "same",
                                    "steps/appearance-theme.png": "changed"})
            self.assertEqual((rec["verdict"], rec["visual"]["changed"], rec["visual"]["baselined"]), ("pass", 1, 3))
            for mode in ("light", "dark"):
                (out / "after" / f"{mode}.png").unlink()
            rec = u.build_record(out, repo="o/r", pr=83006, head=HEAD)
            self.assertNotIn("missing after/light.png", rec["runs"][0].get("note", ""))
            self.assertEqual(rec["visual"]["changed"], 1)


if __name__ == "__main__":
    unittest.main()
