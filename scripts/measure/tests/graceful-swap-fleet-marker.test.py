#!/usr/bin/env python3
"""graceful-swap-fleet.py names why a save drew nothing from the chat pages' DOM: no GSW marker in the edit's element
means the component never re-rendered, a marker means it drew out of the watched rect. Compiles no_change_cause and
marker_dom alone from the source, so the test needs none of the fleet script's imports."""
import ast
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = open(os.path.join(HERE, "..", "graceful-swap-fleet.py"), encoding="utf-8").read()


def methods():
    tree = ast.parse(SOURCE)
    markers = next(n for n in tree.body if isinstance(n, ast.Assign) and getattr(n.targets[0], "id", "") == "MARKERS")
    fns = [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef) and n.name in ("no_change_cause", "marker_dom", "recorder_after")]
    scope = {"log": lambda text: None}
    exec(compile(ast.Module(body=[markers, *fns], type_ignores=[]), "graceful-swap-fleet.py", "exec"), scope)
    fleet = type("Fleet", (), {"no_change_cause": scope["no_change_cause"], "marker_dom": scope["marker_dom"]})
    fleet.recorder_after = staticmethod(scope["recorder_after"])
    return fleet


class Fake(methods()):
    def __init__(self, foot_texts, rows=5):
        self.foot_texts, self.rows = foot_texts, rows
        self.chats = {"a": {"pane": "pa"}, "b": {"pane": "pb"}}
        self.results = {"latency": {}}

    def page_sources(self):
        return {"a": 1, "b": 1}

    def overlay_status(self):
        return "on"

    def timing_lines(self):
        return self.rows

    def dev_log_tail(self):
        return ""

    def window_change(self, film):
        """The production method reads a captured movie; this fixture only tests the cause text around it."""
        return "window change fixture"

    def rpc(self, method, params, timeout):
        assert params["selector"] == ".acpmux-composer-foot"
        text = self.foot_texts[{"pa": "a", "pb": "b"}[params["pane"]]]
        return {"elements": [] if text is None else [{"text": text}]}


class MarkerCause(unittest.TestCase):
    """Step 61294ed3 (2026-11-28): the pages took the save, nothing drew, and the cause could not say why."""

    def test_not_rerendered(self):
        cause = Fake({"a": "GT m1 Normal", "b": "GT m1 Normal"}).no_change_cause("composer", 0)
        self.assertIn("did not re-render", cause)

    def test_drew_out_of_sight(self):
        fleet = Fake({"a": "GT m1 NormalGSW", "b": "GT m1 Normal"})
        cause = fleet.no_change_cause("composer", 0)
        self.assertIn("holds the GSW marker in chat-a", cause)
        self.assertEqual(fleet.results["latency"]["composer-cause"]["marker"]["b"]["marker"], False)

    def test_no_element_is_named(self):
        self.assertIn("not on the page", Fake({"a": None, "b": None}).no_change_cause("composer", 0))

    def test_settings_has_no_marker_read(self):
        fleet = Fake({"a": "", "b": ""})
        self.assertEqual(fleet.marker_dom("settings"), {})
        self.assertNotIn("marker", fleet.no_change_cause("settings", 0).split("watched region")[1])


class NoFrameAfterSave(unittest.TestCase):
    """Step 6a6776353c48 (cmux20-bench, 2026-12-03): a 4.08 s film whose 82 frames all came before the save, every region
    frames_after_trigger 0, both chats' DOM with the marker; the cause said "drew out of the watched rect"."""

    def film(self, after=0):
        region = {"frames_after_trigger": after, "first_change_ms": None}
        rows = [[100.0 + i * 0.05, "complete", True] for i in range(82)] + [[110.0, "idle", False]]
        recorder = Fake.recorder_after(rows, 100.0, 105.5, {"complete": 82, "idle": 1, "stopped_by": "", "x": 1})
        return {"regions": {"focused": region, "unfocused": dict(region)}, "video": {"seconds": 4.08},
                "recorder": recorder}

    def test_recorder_after_counts_the_frames_from_the_save_on(self):
        rec = self.film()["recorder"]
        self.assertEqual(rec["after_save"], {"complete": 0, "idle": 1, "other": 0})
        self.assertEqual(rec["save_at_s"], 5.5)
        self.assertEqual(rec["last_movie_frame_s"], 4.05)
        self.assertEqual(rec["counts"], {"complete": 82, "idle": 1, "stopped_by": ""})

    def test_names_the_film_not_the_rect_and_fits_the_cron_note(self):
        fleet = Fake({"a": "GT m1 NormalGSW", "b": "GT m1 NormalGSW"}, rows=3)
        cause = fleet.no_change_cause("composer", 0, self.film())
        self.assertTrue(cause.startswith("the film has no frame after the save"), cause)
        # perf-cron.py keeps 200 characters of a part's why, after "composer: ": the counts must be in them
        self.assertIn("0 complete, 1 idle", cause[:180])
        self.assertIn("save at 5.5 s, last movie frame 4.05 s", cause)
        self.assertIn("GSW marker in the DOM of chat-a,b", cause)
        self.assertNotIn("watched rect", cause)
        self.assertEqual(fleet.results["latency"]["composer-cause"]["recorder"]["after_save"]["complete"], 0)

    def test_a_film_with_frames_after_the_save_keeps_the_rect_cause(self):
        fleet = Fake({"a": "GT m1 NormalGSW", "b": "GT m1 Normal"})
        self.assertIn("holds the GSW marker in chat-a", fleet.no_change_cause("composer", 0, self.film(after=40)))


if __name__ == "__main__":
    unittest.main()
