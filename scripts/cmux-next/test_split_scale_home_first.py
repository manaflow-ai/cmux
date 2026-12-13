#!/usr/bin/env python3
"""split-scale-bench.py's background(): an app's first cell learns Home (the paneless launch workspace whose close is
refused) before it counts workspaces, so a diagnostic arm's fresh app that starts at s9-browser-w10 never treats Home
as a background workspace with pane None (nightly a4a8e83e step 15520823: newSurface on `pane:None` refused)."""
import itertools
import types
import unittest

from test_split_scale_diag_arms import load


class FakeStress:
    """A window with Home (no pane, close refused) and the measured workspace; new workspaces open with a terminal."""

    def __init__(self):
        self.ids = itertools.count(1)
        self.spaces = {"home": [], "measured": [{"id": "pm", "tabs": [{"id": "tm", "kind": "terminal"}]}]}
        self.refusals, self.busy, self.added = [], [], []

    def workspaces(self):
        return [{"id": w} for w in self.spaces]

    def workspace(self, wid):
        return {"id": wid, "screens": [{"panes": self.spaces[wid]}]} if wid in self.spaces else None

    @staticmethod
    def panes(workspace):
        return [p for s in (workspace or {}).get("screens") or [] for p in s.get("panes") or []]

    def action(self, name, params=None, target="", focus=True):
        if name == "closeWorkspace":
            wid = target.split(":", 1)[1]
            if wid == "home":
                return {"error": {"code": "refused"}}
            self.spaces.pop(wid, None)
        return {}

    def new_workspace(self):
        n = next(self.ids)
        self.spaces[f"w{n}"] = [{"id": f"p{n}", "tabs": [{"id": f"t{n}", "kind": "terminal"}]}]
        return f"w{n}"

    def settled_tabs(self, wid, pane):
        if pane is None:
            raise AssertionError("a background workspace with no pane (Home counted as background)")
        return next(p["tabs"] for p in self.spaces[wid] if p["id"] == pane)

    def add_tab(self, wid, pane, kind):
        self.added.append((wid, pane, kind))

    def make_busy(self, tab):
        self.busy.append(tab)

    def show(self, wid):
        pass


class HomeFirst(unittest.TestCase):
    def test_a_fresh_app_starting_at_w10_learns_home_first(self):
        bench = load()
        bench.STRESS = types.SimpleNamespace(wait=lambda predicate, seconds, step=0.25: predicate())
        run = types.SimpleNamespace(stress=FakeStress())
        bench.background(run, 10, "measured")
        self.assertEqual(run.home_workspaces, {"home"})
        self.assertEqual(len(run.stress.busy), 9)
        self.assertNotIn("home", run.busy_workspaces)
        self.assertEqual(run.stress.added, [])


if __name__ == "__main__":
    unittest.main()
