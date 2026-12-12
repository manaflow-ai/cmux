"""The motion frames palette arms read the palette from the app (cmux#67976).

Before, a Cmd-P that opened no palette on screen and a palette the capture missed both read
"nothing changed on screen": the run never asked the app whether its palette was open. Each
palette recording now starts with the palette in the state it needs and fails with the app's
own word (`debug.focus` palette.open) when the key did not open or close it.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "frame-pacing"))

import motion_frames  # noqa: E402


class FakeDriver:
    def __init__(self, opens: list[bool]) -> None:
        self.opens, self.log = list(opens), []

    def read(self, method: str, params=None, timeout: float = 20) -> dict:
        assert method == "debug.focus"
        value = self.opens[0] if len(self.opens) == 1 else self.opens.pop(0)
        return {"palette": {"open": value, "field": "" if value else None}}

    def until(self, check, what: str, seconds: float = 10.0, interval: float = 0.1):
        for _ in range(20):
            if check():
                return True
        self.log.append(what)
        return None

    def settle(self, what: str, read=None, seconds: float = 10.0) -> bool:
        return read() == read() == read()


class PaletteSettled(unittest.TestCase):
    def test_a_palette_that_opened_settles(self) -> None:
        self.assertIsNone(motion_frames._palette_settled(FakeDriver([False, False, True]), True, "open"))

    def test_a_palette_that_never_opened_says_so(self) -> None:
        driver = FakeDriver([False])
        self.assertIs(motion_frames._palette_settled(driver, True, "open"), False)
        self.assertEqual(driver.log, ["open: open=True"])

    def test_a_palette_that_stayed_open_says_so(self) -> None:
        self.assertIs(motion_frames._palette_settled(FakeDriver([True]), False, "close"), True)

    def test_no_reply_reads_closed(self) -> None:
        driver = FakeDriver([False])
        driver.read = lambda *a, **k: {"error": "unavailable"}
        self.assertIsNone(motion_frames._palette_settled(driver, False, "closed"))


if __name__ == "__main__":
    unittest.main()
