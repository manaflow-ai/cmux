"""The newtab and web_pane rows ask again while the app's catalog lags the daemon's apps-list.

`install_customize` returns once the daemon's `apps-list` holds the new version, but the Mac app's own catalog can
still lag it. 2026-12-01: step 8d7d2eff (NIGHTLY 4653689172001) failed web_pane because `app.open` answered "This app
has no page to open" for a page `web_pages` already listed. Step e4ae6df8 (NIGHTLY 4657279696301) failed newtab with
no cmux.newtab/1 view for 20 s, while ext_new, widget and newtab_widget drew theirs. The checks: each row passes
when the app catches up within its bound, records `open_attempts`, and still fails when the app never catches up.
Run: python3 -I scripts/measure/tests/ext-rows-catalog-lag.test.py
"""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("catalog_lag_row_driver",
                                              Path(__file__).resolve().parent.parent / "ext-rows-nightly.py")
driver = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = driver
spec.loader.exec_module(driver)

NO_PAGE = {"error": {"code": "unavailable", "message": "app.open unavailable: This app has no page to open.",
                     "data": {"reason": "This app has no page to open."}}}


class NewTabCopy:
    """A copy whose first `lag` new tabs mount no page."""

    def __init__(self, lag):
        self.lag, self.tabs, self.word = lag, 0, None
        self.ctx = SimpleNamespace(token="tok", ext=lambda argv, timeout=30: {"exit": 0}, rpc=self.rpc)

    def rpc(self, method, params, timeout=10):
        if method != "action.run" or params.get("action") != "newTab.page":
            raise AssertionError(f"expected a New Tab page action, got {method} {params}")
        self.tabs += 1
        return {"ran": True}

    def install(self, ctx, manifest, files):
        self.word = files["main.js"]
        return {"installed": True}

    def views(self, ctx, interface=None):
        if self.tabs <= self.lag:
            return []
        word = "tok saved tab" if "saved tab" in self.word else "tok new tab"
        return [{"interface": "cmux.newtab/1", "texts": [word]}]

    def run(self):
        with patch.object(driver, "install_customize", self.install), patch.object(driver, "views", self.views), \
                patch.object(driver, "logs_with", lambda *a, **k: []), patch.object(driver, "app_pid", lambda c: 1), \
                patch.object(driver, "newtab_script", lambda w: w), \
                patch.object(driver, "wait_for", lambda probe, wait=0, step=0: probe()):
            return driver.row_newtab(self.ctx)


class WebPaneCopy:
    """A copy whose first `lag` app.open calls answer "no page to open"."""

    def __init__(self, lag):
        self.lag, self.opens = lag, 0
        self.ctx = SimpleNamespace(token="tok", rpc=self.rpc)

    def rpc(self, method, params, timeout=10):
        if method == "action.run":
            self.opens += 1
            return NO_PAGE if self.opens <= self.lag else {"ran": True}
        if method == "snapshot.get":
            return {"tabs": [{"page": f"app:{driver.CUSTOMIZE_APP}"}]} if self.opens > self.lag else {}
        return {}

    def run(self):
        record = {"web_pages": [{"interface": "cmux.pane/1", "entry": "index.html"}]}
        with patch.object(driver, "install_customize", lambda c, m, f: {"installed": True}), \
                patch.object(driver, "app_record", lambda c: record), \
                patch.object(driver, "capture_marker", lambda c, name, marker: {"drawn": True}), \
                patch.object(driver.time, "sleep", lambda s: None), \
                patch.object(driver, "wait_for", lambda probe, wait=0, step=0: probe()):
            return driver.row_web_pane(self.ctx)


class CatalogLagTests(unittest.TestCase):
    def test_newtab_passes_on_the_second_tab_when_the_first_mounted_no_page(self):
        out = NewTabCopy(lag=1).run()
        self.assertTrue(out["checks"]["new_tab_shows_page"])
        self.assertTrue(out["checks"]["save_changed_page"])
        self.assertEqual(out["open_attempts"], 2)

    def test_newtab_still_fails_when_no_tab_ever_mounts_the_page(self):
        copy = NewTabCopy(lag=99)
        out = copy.run()
        self.assertFalse(out["checks"]["new_tab_shows_page"])
        self.assertEqual(copy.tabs, 3)

    def test_newtab_opens_one_tab_when_the_first_draws(self):
        copy = NewTabCopy(lag=0)
        out = copy.run()
        self.assertTrue(out["checks"]["new_tab_shows_page"])
        self.assertEqual(copy.tabs, 1)

    def test_web_pane_asks_again_while_app_open_has_no_page(self):
        out = WebPaneCopy(lag=2).run()
        self.assertTrue(out["checks"]["open_answered"])
        self.assertTrue(out["checks"]["page_tab_open"])
        self.assertEqual(out["open_attempts"], 3)

    def test_web_pane_still_fails_when_the_page_never_appears(self):
        clock = iter(range(0, 1000, 5))
        with patch.object(driver.time, "monotonic", lambda: next(clock)):
            out = WebPaneCopy(lag=999).run()
        self.assertFalse(out["checks"]["open_answered"])
        self.assertLess(out["open_attempts"], 10)


if __name__ == "__main__":
    unittest.main()
