#!/usr/bin/env python3
"""One agent cursor: every native surface that draws an agent's cursor (Computer Use on the
desktop, browser use in a window, the terminal's Computer Use preview, the Cloud desktop view)
draws Packages/Shared/CmuxAgentCursorKit's AgentCursorKite. A second Swift implementation (its own
pointer shape, its own kite gradient, its own ripple) must not come back.

Lawrence, 2026-12-01: "make sure browser use cursors uses same cursor as the one used in computer
use". Before this test, browser use drew a gray glass dart (CmuxNextAgentCursor/AgentCursorLayer)
while Computer Use drew the blue kite (CmuxRemote/AgentCursorOverlay), and the terminal preview a
third, smaller kite of its own.
"""
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT = "Packages/Shared/CmuxAgentCursorKit/"

# The kite's geometry: its logo-grid corner and its gradient's first stop.
KITE_CORNER = re.compile(r"168(\.0)?\s*,\s*91(\.0)?\b")
KITE_TOP_STOP = re.compile(r"0x62\s*/\s*255\s*,\s*green:\s*0xD8", re.I)
# A pointer shape of one's own.
POINTER_PATH = re.compile(r"\b(static|class)\s+(let|var|func)\s+(arrowPath|pointerPath|kitePath|cursorPath|dartPath)\b")
MENTIONS_AGENT_CURSOR = re.compile(r"agent[ _-]?cursor|AgentCursor", re.I)

# Files outside the kit allowed to carry kite geometry, and why. Not Swift drawing an agent's
# cursor: each draws the logo, or draws where the Swift package cannot run.
GEOMETRY_ALLOWED = {
    # The menu bar status item draws the Computer Use logo (an icon, not a cursor).
    "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/MenuBarIcon.swift",
}

# The surfaces that draw an agent cursor, and must do it with the kit.
HOSTS = {
    "Packages/macOS/CmuxRemote/Sources/CmuxRemoteComputerUse/AgentCursorOverlay.swift": "Computer Use (desktop)",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentCursor/AgentCursorLayer.swift": "browser use (window overlay)",
    "Packages/macOS/CmuxNext/Sources/CmuxNextTerminal/TerminalComputerUsePreview.swift": "terminal Computer Use preview",
}


def swift_files(*patterns: str) -> list[str]:
    """Tracked Swift files outside the kit that match any of `patterns` (git grep, extended regex),
    so the scan reads only candidates."""
    args = ["git", "grep", "-l", "-i", "-E"]
    for pattern in patterns:
        args += ["-e", pattern]
    out = subprocess.run(args + ["--", "*.swift"], cwd=ROOT, capture_output=True, text=True)
    return [line for line in out.stdout.splitlines() if not line.startswith(KIT)]


class OneAgentCursorTest(unittest.TestCase):
    def test_only_the_kit_draws_the_kite(self):
        offenders = []
        for path in swift_files(r"168(\.0)?[[:space:]]*,[[:space:]]*91", r"0x62[[:space:]]*/[[:space:]]*255"):
            if path in GEOMETRY_ALLOWED:
                continue
            text = (ROOT / path).read_text(encoding="utf-8", errors="replace")
            if KITE_CORNER.search(text) or KITE_TOP_STOP.search(text):
                offenders.append(path)
        self.assertEqual(offenders, [], "these files draw the agent cursor's kite themselves; use AgentCursorKite "
                                        "(Packages/Shared/CmuxAgentCursorKit)")

    def test_no_agent_cursor_has_a_pointer_shape_of_its_own(self):
        offenders = []
        for path in swift_files(r"(arrowPath|pointerPath|kitePath|cursorPath|dartPath)"):
            text = (ROOT / path).read_text(encoding="utf-8", errors="replace")
            if MENTIONS_AGENT_CURSOR.search(text) and POINTER_PATH.search(text):
                offenders.append(path)
        self.assertEqual(offenders, [], "a second agent cursor shape; draw AgentCursorKite instead")

    def test_every_cursor_surface_draws_the_kit(self):
        for path, surface in HOSTS.items():
            text = (ROOT / path).read_text(encoding="utf-8")
            with self.subTest(surface=surface):
                self.assertIn("import CmuxAgentCursorKit", text)
                self.assertIn("AgentCursorKite(", text, f"{surface} must draw the shared AgentCursorKite")

    def test_the_kit_is_the_one_pointer(self):
        kite = (ROOT / KIT / "Sources/CmuxAgentCursorKit/AgentCursorKite.swift").read_text(encoding="utf-8")
        self.assertRegex(kite, KITE_CORNER, "the kit holds the kite's geometry")
        self.assertRegex(kite, KITE_TOP_STOP, "the kit holds the kite's gradient")


if __name__ == "__main__":
    unittest.main()
