#!/usr/bin/env python3
"""tour.py's `history` and `hold`: a tour can open a chat with saved history in its loading and loaded states."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next/media"))
import tour  # noqa: E402


def load(data):
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "t.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return tour.load_tour(path)


class TourHistoryTests(unittest.TestCase):
    def test_the_chat_states_tours_load(self):
        for path in sorted((ROOT / "scripts/cmux-next/media/chat-states").glob("*.json")):
            loaded = tour.load_tour(path)
            self.assertEqual(loaded["history"]["turns"], 40, path)

    def test_history_and_hold_are_kept(self):
        loaded = load({"title": "t", "history": {"turns": 12, "noise": 2},
                       "steps": [{"title": "a", "hold": True, "rpc": {"method": "action.run",
                                                                     "params": {"url": "{history_link}"}}},
                                 {"title": "b", "hold": False}]})
        self.assertEqual(loaded["history"], {"turns": 12, "noise": 2})
        self.assertEqual([step.get("hold") for step in loaded["steps"]], [True, False])

    def test_bad_history_and_hold_are_refused(self):
        for history in ({"turns": 0}, {"turns": "40"}, {"turns": 40, "noise": -1}, {"turns": 40, "extra": 1}, []):
            with self.assertRaises(tour.TourError, msg=history):
                load({"title": "t", "history": history, "steps": [{"title": "a"}]})
        with self.assertRaises(tour.TourError):
            load({"title": "t", "steps": [{"title": "a", "hold": "yes"}]})

    def test_hold_file_holds_and_releases(self):
        with tempfile.TemporaryDirectory() as folder:
            app = tour.App.__new__(tour.App)
            app.hold_path = Path(folder) / "attach"
            reached = Path(f"{app.hold_path}.reached")
            reached.write_text("")
            app.hold_attach(True)
            self.assertTrue(app.hold_path.exists())
            self.assertFalse(reached.exists(), "a new hold waits for a new attach")
            self.assertFalse(app.attach_held(timeout=0.2))
            reached.write_text("")
            self.assertTrue(app.attach_held(timeout=0.2))
            app.hold_attach(False)
            self.assertFalse(app.hold_path.exists())

    def test_link_scheme_reads_the_build(self):
        import plistlib
        with tempfile.TemporaryDirectory() as folder:
            app = Path(folder) / "x.app"
            (app / "Contents").mkdir(parents=True)
            with (app / "Contents/Info.plist").open("wb") as f:
                plistlib.dump({"CFBundleURLTypes": [{"CFBundleURLSchemes": ["cmux-dev-abc"]}]}, f)
            self.assertEqual(tour.link_scheme(app), "cmux-dev-abc")


if __name__ == "__main__":
    unittest.main()
