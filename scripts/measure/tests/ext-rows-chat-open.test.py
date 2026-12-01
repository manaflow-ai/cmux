"""The chat fixture's open: `agent.openSessionWorkspace` with wait False answers before the workspace exists (no
`created` ids), so the fixture opens under its own key and shows that key once the app lists it. NIGHTLY
4650637388201's composer row read "no agent chat opened" when it took the empty `created` as no workspace."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "ext_rows_chat_widget_open", Path(__file__).resolve().parent.parent / "ext-rows-chat-widget.py")
fixture = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = fixture
spec.loader.exec_module(fixture)

NOT_LISTED = {"error": {"code": "not_found", "message": "no workspace"}}


class App:
    """The control socket as the open sees it: the open answers at once (no ids); the workspace is listed later."""

    def __init__(self, listed_after: int, open_reply=None):
        self.listed_after, self.open_reply, self.calls = listed_after, open_reply, []

    def rpc(self, method, params=None, timeout=30):
        self.calls.append(params)
        if params["action"] == "agent.openSessionWorkspace":
            return self.open_reply or {"action": "agent.openSessionWorkspace", "created": [], "waited": False}
        shows = sum(1 for p in self.calls if p["action"] == "goToWorkspace")
        return {"ran": True} if shows > self.listed_after else NOT_LISTED


class OpenChatTests(unittest.TestCase):
    def open(self, app):
        with patch.object(fixture.time, "sleep"):
            return fixture._open_chat(SimpleNamespace(rpc=app.rpc), "s-1")

    def test_an_open_that_answers_before_its_workspace_exists_is_shown_once_listed(self):
        app = App(listed_after=3)
        _, workspace, shown = self.open(app)
        key = app.calls[0]["args"]["key"]
        self.assertEqual(workspace, key)
        self.assertNotIn("error", shown)
        self.assertEqual({p["args"]["workspace"] for p in app.calls[1:]}, {key})

    def test_a_refused_open_has_no_workspace_and_shows_nothing(self):
        app = App(listed_after=0, open_reply={"error": {"code": "invalid_args"}})
        _, workspace, shown = self.open(app)
        self.assertIsNone(workspace)
        self.assertIn("error", shown)
        self.assertEqual(len(app.calls), 1)

    def test_a_workspace_never_listed_gives_up_at_the_deadline(self):
        with patch.object(fixture, "OPEN_S", 0):
            _, workspace, shown = self.open(App(listed_after=10 ** 6))
        self.assertIsNone(workspace)
        self.assertEqual(shown, NOT_LISTED)


if __name__ == "__main__":
    unittest.main()
