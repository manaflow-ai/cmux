#!/usr/bin/env python3
"""A look of a change that is not Chief's must not be shots of the Chief intro screen (scripts/ci/ui_shot_check.py,
scripts/cmux-next/ui_routes.py, hot-verify.py look's route_plan, ui_proof_verdict.py chief_only).

Leo, 2026-12-08: "you guys need to be able to directly go form one place to the other."

    python3 -I tests/test_ci_ui_shot_check.py
"""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_routes  # noqa: E402
import ui_shot_check  # noqa: E402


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


class ShotCheckTest(unittest.TestCase):
    def test_a_launch_look_of_a_sidebar_change_fails(self):
        receipt = {"flow": {"steps_source": "generic walk"}, "route": {"id": "sidebar/sessions-8", "arrived": False,
                                                                       "note": "before: workspace new failed: x"}}
        why = ui_shot_check.problem([SIDEBAR], receipt)
        self.assertIn("Chief Home", why)
        self.assertIn("cmux ui goto sidebar", why)
        self.assertIn("workspace new failed", why)

    def test_an_arrived_look_passes(self):
        receipt = {"flow": {"steps_source": "generic walk"}, "route": {"id": "sidebar/sessions-8", "arrived": True}}
        self.assertIsNone(ui_shot_check.problem([SIDEBAR], receipt))

    def test_chief_changes_and_unmapped_changes_pass(self):
        receipt = {"flow": {"steps_source": "generic walk"}, "route": {"arrived": False}}
        self.assertIsNone(ui_shot_check.problem([CHIEF, SIDEBAR], receipt))
        self.assertIsNone(ui_shot_check.problem(["docs/x.md"], receipt))

    def test_flows_and_state_files_name_their_own_screens(self):
        for source in ("--state", "look-flows/sidebar-drag.json"):
            receipt = {"flow": {"steps_source": source}, "route": {"arrived": False}}
            self.assertIsNone(ui_shot_check.problem([SIDEBAR], receipt), source)

    def test_read_back_screens_decide(self):
        self.assertIn("every shot is Chief Home", ui_shot_check.problem([AGENT], None, ["home", "home"]))
        self.assertIsNone(ui_shot_check.problem([AGENT], None, ["home", "page:ws-1"]))

    def test_cli_reads_sidecars_and_manifests(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "paths.txt").write_text(AGENT + "\n")
            good, bad = tmp / "good", tmp / "bad"
            good.mkdir(), bad.mkdir()
            (good / "a.png.json").write_text(json.dumps({"where": {"top_page": "page:ws"}}))
            (bad / "manifest.json").write_text(json.dumps({"steps": [{"shot": "x", "where": {"top_page": "home"}}]}))
            self.assertEqual(ui_shot_check.main(["--paths-file", str(tmp / "paths.txt"), str(good)]), 0)
            self.assertEqual(ui_shot_check.main(["--paths-file", str(tmp / "paths.txt"), str(bad)]), 1)


class LookTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hv = load("hot_verify_routes", ROOT / "scripts/cmux-next/hot-verify.py")
        cls.verdict = load("ui_proof_verdict_routes", ROOT / "scripts/ci/ui_proof_verdict.py")

    def test_generic_walk_opens_the_changes_route(self):
        steps, info = self.hv.route_plan({"changed": [SIDEBAR]}, {"steps_source": "generic walk"})
        self.assertEqual(info["id"], "sidebar/sessions-8")
        self.assertEqual(len(steps), 8)
        self.assertFalse(info["arrived"])

    def test_chief_change_needs_no_steps(self):
        steps, info = self.hv.route_plan({"changed": [CHIEF]}, {"steps_source": "generic walk"})
        self.assertEqual((steps, info["arrived"]), ([], True))

    def test_a_flow_keeps_the_launch_screen(self):
        steps, info = self.hv.route_plan({"changed": [SIDEBAR]}, {"steps_source": "look-flows/x.json"})
        self.assertEqual(steps, [])
        self.assertIn("own screens", info["note"])

    def test_the_proof_record_fails_a_chief_only_look(self):
        stuck = {"plan": {"changed": [SIDEBAR]}, "flow": {"steps_source": "generic walk"},
                 "route": {"id": "sidebar/sessions-8", "arrived": False}}
        self.assertIn("Chief Home", self.verdict.chief_only(stuck))
        self.assertIsNone(self.verdict.chief_only({**stuck, "route": {"arrived": True}}))
        older = {k: v for k, v in stuck.items() if k != "route"}
        self.assertIsNone(self.verdict.chief_only(older))


if __name__ == "__main__":
    unittest.main()
