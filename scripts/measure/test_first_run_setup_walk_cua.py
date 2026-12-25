"""first-run-setup-walk-cua.py reads CuaDriver's tree and presses Make cmux Yours' Continue by its own read's token."""
import importlib.util
import sys
import unittest
from io import StringIO
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("frsw_cua", Path(__file__).with_name("first-run-setup-walk-cua.py"))
frsw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(frsw)

TREE = "\n".join([
    '- [0] AXWindow "Make cmux Yours"',
    '  - [1] AXWebArea (Make cmux Yours)',
    '    - [2] AXStaticText value="Pick a theme"',
    '    - [3] AXButton "Skip"',
    '    - [4] AXButton (Continue) help="Return"',
])


def fake_call(calls):
    def call(tool, args):
        calls.append((tool, args))
        if tool == "list_windows":
            return {"windows": [{"window_id": 7, "title": "Make cmux Yours", "is_on_screen": True},
                                {"window_id": 8, "title": "", "is_on_screen": False}]}
        if tool == "get_window_state":
            return {"snapshot_id": "s1", "tree_markdown": TREE}
        return {"status": "ok"}
    return call


class ReaderTests(unittest.TestCase):
    def run_main(self, *argv):
        calls, out = [], StringIO()
        with patch.object(frsw, "call", fake_call(calls)), patch.object(frsw, "app_pid", return_value=42), \
                patch.object(frsw.os, "access", return_value=True), patch.object(sys, "argv", ["x", *argv]), \
                patch("sys.stdout", out):
            try:
                frsw.main()
                code = 0
            except SystemExit as e:
                code = e.code
        return code, out.getvalue(), calls

    def test_text_lists_the_page_strings_and_counts(self):
        code, out, _ = self.run_main("b", "text")
        self.assertEqual(code, 0)
        for s in ("Make cmux Yours", "Pick a theme", "Skip", "Continue", "Return"):
            self.assertIn(s, out.splitlines())
        self.assertIn("FRSW-COUNT read=5 windows=1 cut=0", out)

    def test_press_clicks_the_first_label_found_with_its_reads_token(self):
        code, out, calls = self.run_main("b", "press", "Continue", "Skip")
        self.assertEqual((code, out.strip()), (0, "Continue"))
        click = [a for t, a in calls if t == "click"]
        self.assertEqual(click, [{"pid": 42, "window_id": 7, "element_token": "s1:4"}])

    def test_press_with_no_such_button_exits_1(self):
        code, _, calls = self.run_main("b", "press", "Start chatting")
        self.assertEqual(code, 1)
        self.assertFalse([t for t, _ in calls if t == "click"])


if __name__ == "__main__":
    unittest.main()
