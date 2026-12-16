#!/usr/bin/env python3
"""A look of a change that is not Chief's must not be shots of the Chief intro screen (scripts/ci/ui_shot_check.py,
ui_proof_verdict.py chief_only). The routes it reads are cmux's (scripts/cmux-next/ui_routes.py, routes.json), so it runs
against a cmux checkout (run_guards.py).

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


class ProofRecordTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.verdict = load("ui_proof_verdict_routes", ROOT / "scripts/ci/ui_proof_verdict.py")

    def test_the_proof_record_fails_a_chief_only_look(self):
        stuck = {"plan": {"changed": [SIDEBAR]}, "flow": {"steps_source": "generic walk"},
                 "route": {"id": "sidebar/sessions-8", "arrived": False}}
        self.assertIn("Chief Home", self.verdict.chief_only(stuck))
        self.assertIsNone(self.verdict.chief_only({**stuck, "route": {"arrived": True}}))
        older = {k: v for k, v in stuck.items() if k != "route"}
        self.assertIsNone(self.verdict.chief_only(older))


if __name__ == "__main__":
    unittest.main()
