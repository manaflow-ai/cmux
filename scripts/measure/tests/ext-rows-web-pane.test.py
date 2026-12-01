"""The web_pane row's open: the Mac app lists its app records again only after `apps-changed`, so an `app.open`
sent right after the daemon took the save can meet the previous row's manifest and be refused "no page". The row
asks again until the app's mirror holds the new version, and still fails a page that never opens."""
from __future__ import annotations

import importlib.util
import sys
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("web_pane_row_driver", Path(__file__).resolve().parent.parent / "ext-rows-nightly.py")
driver = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = driver
spec.loader.exec_module(driver)

NO_PAGE = {"error": {"code": "unavailable", "message": "app.open unavailable: This app has no page to open."}}
TAB = f"app:{driver.CUSTOMIZE_APP}"


class Ctx(SimpleNamespace):
    def __init__(self, opens):
        super().__init__(token="rows1764500000", control=True, opens=list(opens), sent=[])

    def rpc(self, method, params, timeout=0):
        self.sent.append(method)
        if method == "action.run":
            return self.opens.pop(0) if len(self.opens) > 1 else self.opens[0]
        if method == "snapshot.get":
            opened = any(o.get("ok") for o in [r for r in self.history() if isinstance(r, dict)])
            return {"tabs": [TAB]} if opened else {"tabs": []}
        return {}

    def history(self):
        return [{"ok": True}] if self.sent.count("action.run") and not self.opens[0].get("error") else []


class WebPaneOpenTests(unittest.TestCase):
    def run_row(self, opens):
        ctx = Ctx(opens)
        record = {"web_pages": [{"interface": "cmux.pane/1", "root": "web", "entry": "index.html"}]}
        with patch.object(driver, "install_customize", return_value={"installed": True}), \
                patch.object(driver, "app_record", return_value=record), \
                patch.object(driver, "capture_marker", return_value={"drawn": True}), \
                patch.object(time, "sleep", lambda _s: None):
            return driver.row_web_pane(ctx), ctx

    def test_a_stale_mirror_refusal_is_asked_again_until_the_page_opens(self):
        out, ctx = self.run_row([NO_PAGE, NO_PAGE, {"ok": True}])
        self.assertTrue(out["checks"]["open_answered"], out)
        self.assertTrue(out["checks"]["page_tab_open"], out)
        self.assertEqual(out["open_tries"], 3)
        self.assertEqual(ctx.sent.count("action.run"), 3)

    def test_a_page_that_never_opens_still_fails(self):
        clock = iter(range(0, 10_000, 5))
        with patch.object(driver.time, "monotonic", lambda: next(clock)):
            out, _ = self.run_row([NO_PAGE])
        self.assertFalse(out["checks"]["open_answered"], out)
        self.assertEqual(out["open"], NO_PAGE)
        self.assertGreater(out["open_tries"], 1)


if __name__ == "__main__":
    unittest.main()
