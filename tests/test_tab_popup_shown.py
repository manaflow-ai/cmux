#!/usr/bin/env python3
"""The popup step of scripts/cmux-next/tab-keeps-page-live.py shows the popup's own tab, by id.

2026-12-02, tbfix-v2 on cmux-lawrence-2 (journal seq 145-197 of "fast-close 1 after 0.05 s"): a Cmd-click in page A
opened popup B. `browser.page.tabs` listed B before the pane selected it, so the step's page read with no tab went to
the focused tab of that moment, A. That read also parked the now hidden A for automation (`agent-host lend`). It
answered "page-a", so the step sent Cmd-Shift-] to show B. The pane had selected B (its last tab) meanwhile, and the
key wrapped to the pane's first tab, the agent chat (`selectTab source=cli`, no person's key in the journal). Cmd-W
then closed the chat; B stayed open.

A fake app plays that order: the pane selects the popup one call after the list names it.
"""
from __future__ import annotations

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next"))
import tab_popup_shown  # noqa: E402

TITLES = {"agent": None, "a": "page-a", "b": "page-b"}


class FakeApp:
    """One pane: the agent chat, page A, and popup B, which the pane selects one call after the list names it."""

    def __init__(self, selects_popup_after=1, selects_popup=True):
        self.strip = ["agent", "a", "b"]
        self.shown = "a"
        self.calls = 0
        self.selects_popup_after = selects_popup_after if selects_popup else None
        self.selected = []  # every tab the pane showed after the click
        self.reads_of_hidden = []  # page reads that went to a tab the pane did not show (each parks it)

    def _tick(self):
        self.calls += 1
        if self.selects_popup_after is not None and self.calls > self.selects_popup_after:
            self.selects_popup_after = None
            self._show("b")

    def _show(self, tab):
        self.shown = tab
        self.selected.append(tab)

    def tabs(self):
        listed = [{"id": t, "title": TITLES[t], "focused": t == self.shown} for t in self.strip if t != "agent"]
        self._tick()
        return listed

    def title(self, tab=None):
        # The read resolves its tab when it arrives; the pane can select another before it answers.
        target = tab or self.shown
        self._tick()
        if target != self.shown:
            self.reads_of_hidden.append(target)
        return TITLES[target]

    def key(self, name, modifiers):
        self._tick()
        if name in "[]" and modifiers == ["command", "shift"]:
            at = self.strip.index(self.shown)
            self._show(self.strip[(at + (1 if name == "]" else -1)) % len(self.strip)])

    def select(self, tab):
        self._tick()
        self._show(tab)

    def until(self, predicate, seconds):
        for _ in range(int(seconds * 5)):
            value = predicate()
            if value:
                return value
            self._tick()
        return None


class ShowPopupTests(unittest.TestCase):
    def test_a_popup_the_app_selects_late_stays_shown(self):
        app = FakeApp(selects_popup_after=1)
        before = {"a"}
        popup = tab_popup_shown.new_tab(before, app.tabs())
        self.assertEqual(popup, "b")
        self.assertTrue(tab_popup_shown.show_popup(app, popup))
        self.assertEqual(app.shown, "b", "Cmd-W must close the popup, not the tab shown instead")
        self.assertNotIn("agent", app.selected, "the step must never show another tab than the popup")

    def test_the_step_reads_no_hidden_page(self):
        # A read of a hidden tab parks it for automation: the step must not change what it checks.
        app = FakeApp(selects_popup_after=1)
        popup = tab_popup_shown.new_tab({"a"}, app.tabs())
        tab_popup_shown.show_popup(app, popup)
        self.assertEqual(app.reads_of_hidden, [])

    def test_a_popup_opened_behind_its_opener_is_shown(self):
        app = FakeApp(selects_popup=False)
        popup = tab_popup_shown.new_tab({"a"}, app.tabs())
        self.assertTrue(tab_popup_shown.show_popup(app, popup))
        self.assertEqual(app.selected, ["b"])

    def test_a_popup_shown_at_once_is_left_as_it_is(self):
        app = FakeApp(selects_popup_after=0)
        popup = tab_popup_shown.new_tab({"a"}, app.tabs())
        self.assertTrue(tab_popup_shown.show_popup(app, popup))
        self.assertEqual(app.selected, ["b"])

    def test_focused_and_new_tab_read_the_list(self):
        listed = [{"id": "a", "focused": False}, {"id": "b", "focused": True}]
        self.assertEqual(tab_popup_shown.focused(listed), "b")
        self.assertIsNone(tab_popup_shown.focused([{"id": "a"}]))
        self.assertIsNone(tab_popup_shown.new_tab({"a", "b"}, listed))


if __name__ == "__main__":
    unittest.main()
