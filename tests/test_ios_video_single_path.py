#!/usr/bin/env python3
"""Every video the iPhone app plays goes through CmuxStreamingVideo.

A large video streams to the native player in byte ranges (`StreamingVideo.asset(for:)`,
`StreamingVideo.player(for:)`): a `cmux-stream:` URL only plays through that door. A surface that
made its own `AVPlayer(url:)` or `AVURLAsset(url:)` would play a stream URL as nothing, and a
small video as before but untimed. This guard fails a playback source that builds a player or a
remote asset itself. Picked videos the phone sends (composer import, thumbnails of a local pick)
read a local file and are listed below.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = [
    ROOT / "Packages/iOS/CmuxConversation/Sources",
    ROOT / "cmux-next-ios/CmuxMobileKit/Sources",
    ROOT / "cmux-next-ios/App",
]
DOOR = ROOT / "Packages/iOS/CmuxConversation/Sources/CmuxStreamingVideo/StreamingVideo.swift"
# Local files the phone itself picked or wrote, never a received video.
LOCAL_ONLY = {
    "Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/ConversationVideoImport.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ComposerVideo.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/Composer/TerminalComposer.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/ChiefMockBackend.swift",
}
PATTERN = re.compile(r"\bAVPlayer\s*\(\s*(url|playerItem)\s*:|\bAVURLAsset\s*\(\s*url\s*:|\bAVAsset\s*\(\s*url\s*:")


def offenders() -> list[str]:
    found = []
    for root in SOURCES:
        if not root.is_dir():
            continue
        for path in sorted(root.rglob("*.swift")):
            rel = path.relative_to(ROOT).as_posix()
            if path == DOOR or rel in LOCAL_ONLY:
                continue
            for number, line in enumerate(path.read_text(errors="ignore").splitlines(), 1):
                code = line.split("//", 1)[0]
                if PATTERN.search(code):
                    found.append(f"{rel}:{number}: {line.strip()}")
    return found


class VideoSinglePathTest(unittest.TestCase):
    def test_no_surface_builds_its_own_player(self) -> None:
        found = offenders()
        self.assertEqual(found, [], "play videos through StreamingVideo.player(for:) / .asset(for:):\n" + "\n".join(found))

    def test_the_door_exists(self) -> None:
        text = DOOR.read_text()
        self.assertIn("public static func asset(for url: URL) -> AVURLAsset", text)
        self.assertIn("public static func player(for url: URL) -> AVPlayer", text)

    def test_the_guard_sees_a_bypass(self) -> None:
        self.assertTrue(PATTERN.search("let p = AVPlayer(url: url)"))
        self.assertTrue(PATTERN.search("AVURLAsset(url: remote)"))
        self.assertFalse(PATTERN.search("StreamingVideo.player(for: url)"))


if __name__ == "__main__":
    sys.exit(unittest.main())
