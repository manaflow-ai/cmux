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
            (out / "video.mp4").write_bytes(b"\0\0\0\x18ftypmp42")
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

    def flow_record(self, pairs, home=(230, 20)):
        """A look whose flow ran: after/ is the launch screen it started from (HOME's shades, the same before and
        after), and flow/before-NAME.png, flow/after-NAME.png are the flow's own screens (PAIRS: name -> shades)."""
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            for stage in ("before", "after"):
                (out / stage).mkdir()
                for theme, shade in zip(("light", "dark"), home):
                    (out / stage / f"{theme}.png").write_bytes(png(shade))
            (out / "flow").mkdir()
            for name, (before, after) in pairs.items():
                (out / "flow" / f"before-{name}.png").write_bytes(png(before))
                (out / "flow" / f"after-{name}.png").write_bytes(png(after))
            (out / "flow" / "after.mp4").write_bytes(b"\0\0\0\x18ftypmp42")  # a flow's video is its own
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"layers": ["web"]},
                "flow": {"name": "chat-snapshot", "steps_source": "look-flows/chat-snapshot.json"}}))
            return u.build_record(out, repo="o/r", pr=74932, head="2" * 40)

    def test_a_flow_is_judged_by_its_own_pairs(self):
        # cmux#74932 (2026-12-14): the chat-snapshot flow drove the change's screen, but the verdict diffed only
        # after/ (Chief Home, where the flow starts) and failed "before/after dark.png unchanged".
        record = self.flow_record({"chat-live": (90, 90), "snapshot-copy": (90, 160)})
        self.assertEqual(record["verdict"], "pass", u.summary(record))
        caps = {c["name"]: c["verdict"] for c in record["captures"]}
        self.assertEqual(caps.get("flow/after-snapshot-copy.png"), "changed")
        self.assertEqual(caps.get("flow/after-chat-live.png"), "same")
        self.assertEqual(u.verdict("web", "", {"web-flows": record}, [])[0], "success")

    def test_a_flow_whose_pairs_are_all_unchanged_fails(self):
        record = self.flow_record({"chat-live": (90, 90), "snapshot-copy": (95, 95)}, home=(230, 20))
        self.refused(record, "look flow: every before/after flow shot unchanged")
        self.assertNotIn("before/after light.png unchanged", u.summary(record))

    def test_a_look_with_no_video_does_not_pass(self):
        # Leo, 2026-12-14: "83132 doesn't have any vids/gifs! also, id like to have 120hz vids/gifs".
        record = self.record()
        record["visual"]["video"], record["video"] = False, None
        state, description = u.verdict("web", "", {"web-flows": record}, [])
        self.assertEqual(state, "failure")
        self.assertTrue(description.startswith(u.NO_VIDEO), description)
        self.assertEqual(u.verdict("web", "https://x.test/after.mp4", {"web-flows": record}, [])[0], "success")
        self.assertEqual(u.verdict("web", "Visual: none (logging)", {"web-flows": record}, [])[0], "success")
        flow = self.flow_record({"chat-live": (90, 90), "snapshot-copy": (90, 160)})
        self.assertEqual(flow["video"], "flow/after.mp4")
        # A video in the body: a file link or a GitHub upload alone on its line; an image upload is a still.
        upload = "https://github.com/user-attachments/assets/0f8c2b1e-1111-4a2b-9c3d-123456789abc"
        for body in ("![after](https://x.test/a/after.mp4)", f"Before:\n\n{upload}\n", '<video src="v.webm">'):
            self.assertEqual(u.verdict("web", body, {"web-flows": record}, [])[0], "success", body)
        for body in (f"![shot]({upload})", "see after.png", "https://x.test/notes.gifts"):
            self.assertEqual(u.verdict("web", body, {"web-flows": record}, [])[0], "failure", body)

    def test_a_fix_with_no_look_waits_for_a_video(self):
        state, description = u.verdict("app", "", {}, [], 7, title="fix: row gap")
        self.assertEqual(state, "pending")
        self.assertTrue(description.startswith(u.NO_VIDEO), description)
        clip = "https://github.com/user-attachments/assets/0f8c2b1e-1111-4a2b-9c3d-123456789abc"
        self.assertEqual(u.verdict("app", clip, {}, [], 7, title="fix: row gap"), ("success", u.FIX_NO_LOOK))
        self.assertEqual(u.verdict("app", "Visual: none (logging)", {}, [], 7, title="fix: row gap")[0], "success")

    def test_different_frames_pass(self):
        record = self.record()
        self.assertEqual(record["verdict"], "pass")
        self.assertEqual(u.verdict("web", "", {"web-flows": record}, [])[0], "success")


if __name__ == "__main__":
    unittest.main()
