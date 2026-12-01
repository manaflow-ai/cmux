"""The composer row's chip legs: the daemon must list the chip, and with the Mac app its label must be drawn.
A capture this Mac refuses leaves the row unproven, never passed; CLI mode checks the listing only."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("composer_row_driver", Path(__file__).resolve().parent.parent / "ext-rows-nightly.py")
driver = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = driver
spec.loader.exec_module(driver)

TOKEN = "rows1764500000"
LABEL = f"CHIP{TOKEN[-6:]}"


def store(chips):
    def op(ctx, name, params=None):
        if name == "apps.composer.list":
            return {"ok": True, "data": {"commands": [{"app": driver.CUSTOMIZE_APP, "name": f"rows{TOKEN[-6:]}"}],
                                         "chips": chips}}
        return {"ok": True, "data": {"mentions": [{"app": driver.CUSTOMIZE_APP, "id": "R-1"}]}}
    return op


class ComposerChipTests(unittest.TestCase):
    def run_row(self, control, chips, drawing=None):
        ctx = SimpleNamespace(token=TOKEN, control=control)
        with patch.object(driver, "install_customize", return_value={"installed": True}), \
                patch.object(driver, "store_op", side_effect=store(chips)), \
                patch.object(driver, "wait_for", side_effect=lambda fn, wait=0: fn()), \
                patch.object(driver, "composer_chip_drawn", return_value=drawing or {}) as drawn:
            return driver.row_composer(ctx), drawn

    def chip(self, label=LABEL):
        return [{"app": driver.CUSTOMIZE_APP, "id": "rows-chip", "label": label, "insert": f"{TOKEN} chip"}]

    def test_cli_mode_checks_the_listing_and_skips_the_drawing(self):
        out, drawn = self.run_row(None, self.chip())
        self.assertTrue(all(out["checks"].values()))
        self.assertIn("chip_drawn", out["skipped_checks"])
        self.assertNotIn("unproven", out)
        drawn.assert_not_called()

    def test_an_unlisted_chip_fails(self):
        out, _ = self.run_row(None, self.chip("other"))
        self.assertIs(out["checks"]["chip_listed"], False)

    def test_app_mode_passes_only_when_drawn(self):
        out, _ = self.run_row("/tmp/sock", self.chip(), {"drawn": True})
        self.assertIs(out["checks"]["chip_drawn"], True)
        out, _ = self.run_row("/tmp/sock", self.chip(), {"drawn": False})
        self.assertIs(out["checks"]["chip_drawn"], False)

    def test_a_refused_capture_is_unproven_not_passed(self):
        out, _ = self.run_row("/tmp/sock", self.chip(), {"drawn": None, "skipped": "capture refused"})
        self.assertTrue(out["unproven"])
        self.assertNotIn("chip_drawn", out["checks"])
        self.assertIn("chip_drawn", out["skipped_checks"])

    def test_the_chat_open_waits_for_its_workspace(self):
        # 2026-11-30..12-01: "wait": False answered `created: []` (the workspace is made in the action's task), so
        # chip_drawn read "agent.openSessionWorkspace returned no workspace" on every NIGHTLY (capmatrix-readback red)
        import ast
        src = (Path(__file__).resolve().parents[1] / "ext-rows-chat-widget.py").read_text()
        for node in ast.walk(ast.parse(src)):
            if isinstance(node, ast.Dict) and any(isinstance(v, ast.Constant) and v.value == "agent.openSessionWorkspace"
                                                  for v in node.values):
                keys = [k.value for k in node.keys if isinstance(k, ast.Constant)]
                self.assertNotIn("wait", keys)
                return
        self.fail("ext-rows-chat-widget.py no longer opens the chat with agent.openSessionWorkspace")


if __name__ == "__main__":
    unittest.main()
