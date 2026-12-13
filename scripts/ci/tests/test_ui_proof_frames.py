"""Duplicate screenshots cannot prove a UI change, even with successful click-through steps."""
import json
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ui_proof_verdict as u  # noqa: E402


def png(shade):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"\0" + bytes([shade] * 3))) + chunk(b"IEND", b""))


class FrameProofTest(unittest.TestCase):
    def record(self, before=(230, 20), after=(255, 45)):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            for stage, shades in (("before", before), ("after", after)):
                (out / stage).mkdir()
                for theme, shade in zip(("light", "dark"), shades):
                    (out / stage / f"{theme}.png").write_bytes(png(shade))
            (out / "steps").mkdir()
            (out / "steps/settings.png").write_bytes(png(120))
            (out / "receipt.json").write_text(json.dumps({"plan": {"layers": ["web"]},
                                                          "steps": [{"name": "settings", "ok": True}]}))
            return u.build_record(out, repo="o/r", pr=81349, head="1" * 40)

    def refused(self, record, reason):
        self.assertEqual(record["verdict"], "fail")
        self.assertEqual(record["runs"][0]["result"], "fail")
        self.assertIn(reason, u.summary(record))
        state, description = u.verdict("web", "", {"web-flows": record}, [])
        self.assertEqual(state, "failure")
        self.assertIn(reason, description)

    def test_identical_before_after(self):
        for after, theme in (((230, 45), "light"), ((255, 20), "dark"), ((230, 20), "dark")):
            with self.subTest(after=after):
                self.refused(self.record(after=after), f"before/after {theme}.png unchanged")

    def test_identical_light_dark(self):
        for stage in ("before", "after"):
            with self.subTest(stage=stage):
                self.refused(self.record(**{stage: (180, 180)}), f"{stage} light/dark identical")

    def test_duplicate_baselines_even_when_after_dark_is_missing(self):
        self.refused(self.record(before=(20, 20), after=(255,)), "before light/dark identical")

    def test_only_before_light_differs(self):
        record = self.record(after=(20, 20))
        self.refused(record, "before/after dark.png unchanged")
        self.assertIn("after light/dark identical", u.summary(record))

    def test_old_pass_cannot_clear_the_gate(self):
        for after, reason in (((255, 20), "before/after dark.png"), ((180, 180), "after light/dark")):
            with self.subTest(after=after):
                record = self.record(after=after)
                record["baseline"].pop("themes")
                record.update(verdict="pass", runs=[{"name": "look", "result": "pass"}])
                state, description = u.verdict("web", "", {"web-flows": record}, [])
                self.assertEqual(state, "failure")
                self.assertIn(reason, description)

    def test_different_frames_pass(self):
        record = self.record()
        self.assertEqual(record["verdict"], "pass")
        self.assertEqual(u.verdict("web", "", {"web-flows": record}, [])[0], "success")


if __name__ == "__main__":
    unittest.main()
