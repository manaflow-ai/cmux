"""The layout_swap row names its sample in sidebar.workspaceListApp before it waits for a drawing, and clears it.

Every 2026-11-28 NIGHTLY read-back (steps 4216d281, abeec0d3, 76a640f3, fcc9fda4, a687e1d5) failed sidebar_drawn and
save_redraws with no cmux.sidebar/1 view at all: the window draws an extension workspace list only for the app the
setting names (#43027; row_sidebar_list sets it and passed in the same runs). The checks: the setting is set before
the first drawing is read, cleared at the end even when a read raises, and a failed set fails the row.
Run: python3 -I scripts/measure/tests/ext-rows-layout-swap.test.py
"""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("layout_swap_row_driver",
                                              Path(__file__).resolve().parent.parent / "ext-rows-nightly.py")
driver = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = driver
spec.loader.exec_module(driver)


class FakeCopy:
    def __init__(self, set_exit=0, raise_on_view=False):
        self.events: list = []
        self.setting = ""
        self.sidebar = False
        self.word = None
        self.set_exit, self.raise_on_view = set_exit, raise_on_view
        self.ctx = SimpleNamespace(token="tok", ext=self.ext)

    def ext(self, argv, timeout=30):
        self.events.append(("set", argv[-1]))
        if self.set_exit == 0:
            self.setting = argv[-1]
        return {"exit": self.set_exit}

    def install(self, ctx, manifest, files):
        self.sidebar = "cmux.sidebar/1" in manifest.get("implements", {})
        self.word = files["main.js"].split('Text("')[1].split('"')[0] if self.sidebar else None
        self.events.append(("install", self.sidebar))
        return {"installed": True}

    def views(self, ctx, interface=None):
        self.events.append(("views", interface))
        if self.raise_on_view:
            raise RuntimeError("socket gone")
        drawn = self.sidebar and self.setting == driver.CUSTOMIZE_APP
        return [{"interface": "cmux.sidebar/1", "texts": [self.word]}] if drawn and interface == "cmux.sidebar/1" else []

    def run(self):
        with patch.object(driver, "install_customize", self.install), patch.object(driver, "views", self.views), \
                patch.object(driver, "logs_with", lambda *a, **k: []), \
                patch.object(driver, "wait_for", lambda probe, wait=0, step=0: probe()):
            return driver.row_layout_swap(self.ctx)


class LayoutSwapSettingTests(unittest.TestCase):
    def test_setting_names_the_sample_before_the_first_read_and_is_cleared(self):
        copy = FakeCopy()
        row = copy.run()
        self.assertEqual(row["checks"], {"installed": True, "setting_set": True, "sidebar_drawn": True,
                                         "save_redraws": True, "stock_sidebar_back": True})
        first_set = copy.events.index(("set", driver.CUSTOMIZE_APP))
        first_view = next(i for i, e in enumerate(copy.events) if e[0] == "views")
        self.assertLess(first_set, first_view)
        self.assertEqual(copy.events[-2], ("set", ""))

    def test_a_refused_set_fails_the_row(self):
        row = FakeCopy(set_exit=1).run()
        self.assertFalse(row["checks"]["setting_set"])
        self.assertFalse(row["checks"]["sidebar_drawn"])

    def test_cleared_even_when_a_read_raises(self):
        copy = FakeCopy(raise_on_view=True)
        with self.assertRaises(RuntimeError):
            copy.run()
        self.assertEqual(copy.events[-1], ("set", ""))


if __name__ == "__main__":
    unittest.main()
