#!/usr/bin/env python3
"""The `cmux ui goto` routes read from Python (scripts/cmux-next/ui_routes.py) and hot-verify.py look's route_plan: a
look opens the screen the change shows, not the Chief intro screen a launch opens. The check that fails a Chief-only
look (ui_shot_check.py) lives with the CI scripts in manaflow-ai/cmux-infra.

Leo, 2026-12-08: "you guys need to be able to directly go form one place to the other."

    python3 -I tests/test_cmux_next_ui_routes.py
"""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
import ui_routes  # noqa: E402


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


SIDEBAR = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/SidebarRow.swift"
AGENT = "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneView.swift"
CHIEF = "Packages/macOS/CmuxNext/Sources/CmuxNextHome/HomeView.swift"


class RoutesTest(unittest.TestCase):
    def setUp(self):
        self.table = ui_routes.load()

    def test_the_rust_table_is_the_one_read(self):
        self.assertTrue(ui_routes.ROUTES.is_file(), ui_routes.ROUTES)
        self.assertGreaterEqual(len(self.table["routes"]), 10)

    def test_paths_pick_their_route(self):
        self.assertEqual(ui_routes.pick(self.table, [SIDEBAR, "README.md"])[0]["id"], "sidebar")
        self.assertEqual(ui_routes.pick(self.table, [AGENT])[0]["id"], "agent-chat")
        self.assertEqual(ui_routes.pick(self.table, ["docs/notes.md"]), (None, []))

    def test_chief_wins_only_alone(self):
        self.assertEqual(ui_routes.pick(self.table, [CHIEF])[0]["id"], "chief")
        self.assertEqual(ui_routes.pick(self.table, [CHIEF, SIDEBAR])[0]["id"], "sidebar")

    def test_a_folder_prefix_is_not_a_name_prefix(self):
        self.assertFalse(ui_routes.covers("Packages/A/CmuxNextHome", "Packages/A/CmuxNextHomeEngine/x.swift"))
        self.assertTrue(ui_routes.covers("Packages/A/CmuxNextHome", "Packages/A/CmuxNextHome/x.swift"))

    def test_expand_leaves_debug_steps_out_of_a_release_copy(self):
        shown, steps, skipped = ui_routes.expand(self.table, "agent-chat/long")
        self.assertEqual(shown, "agent-chat/long")
        self.assertTrue(steps and all("cmux" in s for s in steps))
        self.assertEqual(skipped, ["debug.agent_pane"])
        _, debug_steps, none = ui_routes.expand(self.table, "agent-chat/long", debug=True)
        self.assertEqual(none, [])
        self.assertEqual(debug_steps[-1]["rpc"], "debug.agent_pane")

    def test_counted_variant(self):
        shown, steps, _ = ui_routes.expand(self.table, "sidebar/sessions-3")
        self.assertEqual(shown, "sidebar/sessions-3")
        self.assertEqual([s["cmux"][-1] for s in steps], ["Session 1", "Session 2", "Session 3"])
        self.assertEqual(ui_routes.expand(self.table, "sidebar")[0], "sidebar/sessions-8")
        with self.assertRaises(ui_routes.RouteError):
            ui_routes.expand(self.table, "sidebar/sessions-999")
        with self.assertRaises(ui_routes.RouteError):
            ui_routes.expand(self.table, "nowhere")

    def test_terminal_and_splits_use_the_cli_workspace_readback(self):
        for target, shown in [
            ("terminal", "terminal"),
            ("split", "split/right"),
            ("split/right", "split/right"),
            ("split/grid", "split/grid"),
        ]:
            with self.subTest(target=target):
                self.assertEqual(
                    ui_routes.expand(self.table, target),
                    (shown, [{"cmux": ["ui", "goto", shown, "--no-verify"], "wait": 0.0}], []),
                )


class LookTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hv = load("hot_verify_routes", ROOT / "scripts/cmux-next/hot-verify.py")

    def test_generic_walk_opens_the_changes_route(self):
        steps, info = self.hv.route_plan({"changed": [SIDEBAR]}, {"steps_source": "generic walk"})
        self.assertEqual(info["id"], "sidebar/sessions-8")
        self.assertEqual(len(steps), 8)
        self.assertFalse(info["arrived"])

    def test_chief_change_needs_no_steps(self):
        steps, info = self.hv.route_plan({"changed": [CHIEF]}, {"steps_source": "generic walk"})
        self.assertEqual((steps, info["arrived"]), ([], True))

    def test_no_route_starts_both_sides_from_the_same_screen(self):
        # cmux#82857 (2026-12-14): no route covered the change, so each side shot whatever its launch landed on: the
        # nightly copy opened workspace-1 on a New Tab page, the head's fresh copy opened Chief, and the look compared
        # two different screens. Both sides now run the same start steps: Chief plus workspace-1, on a New Tab page.
        steps, info = self.hv.route_plan({"changed": ["Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Nowhere.swift"]},
                                         {"steps_source": "generic walk"})
        self.assertEqual(steps, self.hv.LOOK_START)
        self.assertEqual(info["id"], "look-start")
        words = [step["cmux"] for step in steps]
        self.assertIn(["workspace", "look-start", "close", "--others"], words)
        self.assertIn(["workspace", "look-start", "rename", "workspace-1"], words)
        self.assertEqual(words[-1], ["tab", "new-page"])
        self.assertIn("same screen", info["note"])

    def test_a_flow_keeps_the_launch_screen(self):
        steps, info = self.hv.route_plan({"changed": [SIDEBAR]}, {"steps_source": "look-flows/x.json"})
        self.assertEqual(steps, [])
        self.assertIn("own screens", info["note"])


if __name__ == "__main__":
    unittest.main()
