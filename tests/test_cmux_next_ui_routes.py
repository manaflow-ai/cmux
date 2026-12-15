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


# The three Settings changes whose looks opened Settings on General, shot the same pixels before and after and posted
# nothing (2026-12-15). Each file list is the PR's; the lines are the keys the PR's own files name (its head's text).
PR_83006 = {  # bdbe0ec7: thumbnail tiles for the visual choices
    "webviews/src/pages/settings/editors.test.tsx": '"appearance.mode"',
    "webviews/src/pages/settings/editors/Editor.tsx": 'import { VisualChoiceEditor } from "./VisualChoiceEditor";',
    "webviews/src/pages/settings/editors/VisualChoiceEditor.tsx": 'import { isVisualChoiceKey } from "./visualChoiceKeys";',
    "webviews/src/pages/settings/editors/editorFaceKind.ts": "",
    "webviews/src/pages/settings/editors/visualChoiceKeys.ts": "\n".join([
        'export const VISUAL_CHOICE_KEYS = new Set([', '"appearance.mode",', '"appearance.backgroundBlur",',
        '"appearance.statusIndicator.style",', '"sidebar.side",', '"appearance.sidebarSurface",',
        '"workspaceColors.indicatorStyle",', '"tabs.barPosition",', '"appearance.chromeStyle",',
        '"layout.splitSizing",', '"agentPane.display.layout.composer",', ']);',
        '"appearance.mode": {', '"appearance.backgroundBlur": {', '"appearance.statusIndicator.style": {']),
    "webviews/src/pages/settings/look.css": ".visual-choice { display: grid; }",
    "webviews/src/pages/settings/settingsControls.gallery.tsx": '"sidebar.side"',
    "webviews/src/pages/settings/visualChoice.test.tsx": '"tabs.barPosition"',
}
PR_83948 = {  # 71b6923e: the terminal cursor picker
    "webviews/src/pages/settings/components/SettingRow.tsx":
        'import { TerminalCursorPicker } from "./TerminalCursorPicker";',
    "webviews/src/pages/settings/components/TerminalCursorPicker.tsx": 'import "../terminalCursor.css";',
    "webviews/src/pages/settings/components/terminalCursorKeys.ts": "\n".join([
        'export const TERMINAL_CURSOR_STYLE_KEY = "terminal.cursorStyle";',
        'export const TERMINAL_CURSOR_BLINK_KEY = "terminal.cursorBlink";',
        'export const TERMINAL_FONT_FAMILY_KEY = "terminal.fontFamily";']),
    "webviews/src/pages/settings/editors.test.tsx": "",
    "webviews/src/pages/settings/terminalCursor.css": ".cursor-picker { display: flex; }",
    "webviews/src/pages/settings/terminalCursorPicker.test.tsx": "",
}
PR_84001 = {  # 3299cb2f: the Tabs and Panes preview
    "webviews/src/pages/settings/components/SectionView.tsx": '{category.id === "tabs" && <TabsPanesPreview />}',
    "webviews/src/pages/settings/components/TabsPanesPreview.tsx": "\n".join([
        'import "../tabsPanesPreview.css";', 'useRowState("tabs.barPosition")', 'useRowState("tabs.verticalTabs")',
        'useRowState("appearance.chromeStyle")', 'useRowState("layout.splitSizing")', 'useRowState("focusRing.style")']),
    "webviews/src/pages/settings/tabsPanesPreview.css": ".tabs-panes-preview { display: grid; }",
    "webviews/src/pages/settings/tabsPanesPreview.test.tsx": "",
}


class SettingsSurfaceTest(unittest.TestCase):
    """Leo, 2026-12-15, on cutting the gate's noise. A Settings change's look goes to the page the change draws, read off the
    Settings page registry, or fails out loud; never General with the same pixels twice and nothing posted."""

    @classmethod
    def setUpClass(cls):
        cls.hv = load("hot_verify_surface", ROOT / "scripts/cmux-next/hot-verify.py")

    def surface(self, files: dict, read_lines: bool = True) -> dict:
        return ui_routes.settings_surface(list(files), (files.get if read_lines else (lambda _path: None)))

    def test_83006_visual_choice_tiles_go_to_appearance(self):
        got = self.surface(PR_83006)
        self.assertEqual((got["category"], got["title"], got["setting"]), ("appearance", "Appearance", "appearance.mode"))

    def test_83948_cursor_picker_goes_to_terminal(self):
        got = self.surface(PR_83948)
        self.assertEqual((got["category"], got["setting"], got["row"]), ("terminal", "terminal.cursorStyle", "Cursor Style"))

    def test_84001_tabs_panes_preview_goes_to_tabs_and_panes(self):
        got = self.surface(PR_84001)
        self.assertEqual((got["category"], got["title"], got["setting"]), ("tabs", "Tabs and Panes", "tabs.barPosition"))

    def test_a_stylesheet_goes_with_the_file_that_imports_it(self):
        # No key read: the page comes from the file names, and terminalCursor.css names the page its importer does.
        for files, page in ((PR_83948, "terminal"), (PR_84001, "tabs")):
            css = [p for p in files if p.endswith(".css")]
            importer = {p: t for p, t in files.items() if "import" in t and any(Path(c).name in t for c in css)}
            got = ui_routes.settings_surface(css + list(importer), lambda p: importer.get(p))
            self.assertEqual(got["category"], page, css)
            self.assertEqual(self.surface(files, read_lines=False)["category"], page)

    def test_the_look_opens_the_page_on_the_release_socket(self):
        steps, info = self.hv.route_plan({"changed": list(PR_83948)}, {"steps_source": "generic walk"},
                                         read=PR_83948.get)
        self.assertEqual(steps, [{"rpc": "settings.open", "params": {"setting": "terminal.cursorStyle"}, "wait": 3.0}])
        self.assertEqual(info["id"], "settings/terminal")
        self.assertEqual(info["surface"]["name"], "Settings > Terminal")
        self.assertNotIn("unreached", info)

    def test_a_page_no_one_can_name_fails_loudly(self):
        changed = ["webviews/src/pages/settings/components/Glow.tsx", "webviews/src/pages/settings/shine.css"]
        got = ui_routes.settings_surface(changed, lambda _path: "const x = 1;")
        self.assertIsNone(got["category"])
        steps, info = self.hv.route_plan({"changed": changed}, {"steps_source": "generic walk"},
                                         read=lambda _path: "const x = 1;")
        self.assertEqual(steps, [])
        self.assertTrue(info["unreached"].startswith(
            "UI look could not run: could not reach the Settings page this change draws ("), info["unreached"])
        self.assertIn("next step: add click-through steps (state64) or `Visual: none (WHY)`", info["unreached"])


if __name__ == "__main__":
    unittest.main()
