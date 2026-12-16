#!/usr/bin/env python3
"""First-launch prompt selection and refusal handling, with a session-scoped fake driver."""
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch, Mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("prompts", ROOT / "launch-fresh-install-prompts.py")
prompts = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prompts)
APP = "cmux NIGHTLY.app"
MESSAGE = "“cmux NIGHTLY” is an app downloaded from the Internet. Are you sure you want to open it?"
OUTER = dict(window_id=2, is_on_screen=True, bounds=dict(x=755, y=116, width=410, height=358))
INNER = dict(window_id=3, is_on_screen=False, bounds=dict(x=830, y=191, width=260, height=208))
TREE = dict(elements=[dict(role="AXStaticText", value=MESSAGE),
                      dict(role="AXButton", title="Open", element_token="open"),
                      dict(role="AXButton", label="Cancel", element_token="cancel")])


class Driver:
    def __init__(self, states, listed=None, refusal=False):
        self.states = states
        self.listed = listed or [OUTER]
        self.refusal = refusal
        self.reads = []
        self.clicks = []

    def call(self, tool, args):
        assert args["pid"] == 100
        if tool == "list_windows":
            return {"windows": self.listed}
        if tool == "get_window_state":
            self.reads.append(args["window_id"])
            return self.states.pop(0)
        assert tool == "click" and self.reads[-1] == args["window_id"]
        self.clicks.append(args)
        return {"error": "expired snapshot"} if self.refusal else {"success": True}


class FirstLaunchProbeTest(unittest.TestCase):
    def answer(self, driver, baseline=(), button="Open"):
        return prompts.answer(driver, 100, OUTER, driver.listed, baseline, button, APP)

    def test_before_open_and_fresh_process_only(self):
        first = (ROOT / "launch-premain.swift").read_text().split('case "first":', 1)[1]
        self.assertLess(first.index("let agentBefore"), first.index("NSWorkspace.shared.openApplication"))
        self.assertIn("return started >= requested", first)
        self.assertIn("copyPath && isNewInstance($0)", first)
        self.assertIn("isNewInstance(launched)", first)
        self.assertNotIn("$0.bundleIdentifier ==", first)
        self.assertIn("processStart(pid) == start", first)

    @patch.object(prompts, "pids", return_value=[100])
    @patch.object(prompts.time, "sleep")
    def test_read_retries_until_buttons_appear(self, sleep, pids):
        driver = Driver([{}, TREE])
        self.assertEqual(prompts.measured_open(driver, 100, 2, set(), APP), "pressed Open on 2")
        self.assertEqual(driver.reads, [2, 2])
        self.assertEqual(driver.clicks, [dict(pid=100, window_id=2, element_token="open", action="press")])

    @patch.object(prompts, "pids", return_value=[100])
    @patch.object(prompts.time, "sleep")
    def test_replacement_after_verification(self, sleep, pids):
        verifying = dict(elements=[dict(role="AXStaticText", value="Verifying…")])
        driver = Driver([verifying] * 3 + [TREE])
        driver.close = Mock()
        def attempt(wid):
            with patch.object(prompts, "CuaSession", return_value=driver):
                return prompts.main(["probe", "cua", "open", "100", str(wid), "1", APP])
        self.assertEqual(attempt(2), 3)
        self.assertFalse(driver.clicks)
        driver.listed = [dict(OUTER, window_id=4)]
        self.assertEqual(attempt(2), 3)  # superseded while the driver was starting
        self.assertFalse(driver.clicks)
        self.assertEqual(attempt(4), 0)
        self.assertEqual([c["window_id"] for c in driver.clicks], [4])
        self.assertEqual(attempt(1), 1)  # baseline is terminal

    @patch.object(prompts, "pids", side_effect=lambda name: [100] if name == prompts.AGENT else [])
    @patch.object(prompts.time, "sleep")
    def test_matrix_stops_on_first_open(self, sleep, pids):
        driver = Driver([TREE], [OUTER, dict(OUTER, window_id=4)])
        driver.close = Mock()
        with patch.object(prompts, "CuaSession", return_value=driver):
            code = prompts.main(["probe", "cua", "press", "Open", "1", "first", APP])
        self.assertEqual(code, 4)
        self.assertEqual(len(driver.clicks), 1)

    def test_padded_layer_uses_enclosed_window_token_for_cleanup(self):
        driver = Driver([{}, TREE], [OUTER, INNER])
        self.assertEqual(self.answer(driver, button="Cancel"), "pressed Cancel on 3")
        self.assertEqual(driver.clicks, [dict(pid=100, window_id=3, element_token="cancel", action="press")])

    def test_unindexed_static_text_and_indexed_button_share_snapshot(self):
        driver = Driver([dict(tree_markdown=f'- AXStaticText = "{MESSAGE}"\n- [12] AXButton "Open"', snapshot_id="abc")])
        self.assertEqual(self.answer(driver), "pressed Open on 2")
        self.assertEqual(driver.clicks[0]["element_token"], "abc:12")

    @patch.object(prompts, "pids", return_value=[200])
    def test_wrong_owner_and_baseline_never_read(self, pids):
        driver = Driver([TREE])
        prompts.measured_open(driver, 100, 2, set(), APP)
        self.answer(driver, baseline={2})
        self.assertFalse(driver.reads)

    def test_unsafe_inner_windows_are_not_read(self):
        for windows, baseline in (([INNER], {3}), ([INNER, dict(INNER, window_id=4)], set()),
                                  ([dict(INNER, pid=200)], set()), ([dict(INNER, is_on_screen=True)], set()),
                                  ([dict(INNER, bounds=dict(INNER["bounds"], x=5))], set())):
            with self.subTest(windows=windows):
                driver = Driver([{}], [OUTER] + windows)
                self.answer(driver, baseline)
                self.assertEqual(driver.reads, [2])
                self.assertFalse(driver.clicks)

    def test_readable_unrelated_window_never_falls_back(self):
        for text in ("“Other cmux NIGHTLY” is an app downloaded from the Internet.", "Allow keychain access?", ""):
            driver = Driver([dict(elements=[dict(role="AXStaticText", value=text), TREE["elements"][1]])], [OUTER, INNER])
            self.answer(driver)
            self.assertEqual(driver.reads, [2])
            self.assertFalse(driver.clicks)

    @patch.object(prompts, "pids", return_value=[100])
    def test_no_click_retry_after_refusal(self, pids):
        driver = Driver([TREE], refusal=True)
        with self.assertRaisesRegex(RuntimeError, "expired snapshot"):
            prompts.measured_open(driver, 100, 2, set(), APP)
        self.assertEqual(len(driver.clicks), 1)

    def test_no_raw_index_or_coordinates(self):
        for button in [dict(role="AXButton", title="Open", element_index=3, frame={}),
                       dict(role="AXButton", title="Open", element_token="t", enabled=False),
                       dict(role="AXMenuButton", title="Open", element_token="t")]:
            driver = Driver([dict(elements=[TREE["elements"][0], button])])
            self.answer(driver)
            self.assertFalse(driver.clicks)


if __name__ == "__main__":
    unittest.main()
