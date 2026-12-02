#!/usr/bin/env python3
"""Swift calls the SDK compiles at CmuxNext's macOS 14 floor whose symbols ship only in a newer OS.

The macOS 27.2 SDK compiles `Logger.isEnabled(type:)` for a macOS 14 target with no availability warning, but the
call links `$s2os6LoggerV9isEnabled4type...`, which only macOS 27's /usr/lib/swift/libswiftos.dylib exports. A DEV
build that used it (ResizeStepLog, #66627) died at launch on a macOS 26 runner: "dyld: Symbol not found" (cmux
screen-share-remote-commands-timing run 46815048731). `OSLog.isEnabled(type:)` is the C `os_log_type_enabled` and
runs everywhere. The compiler does not catch these, so this check does: a name bound to `Logger(` (or typed
`Logger`) in a file, then `.isEnabled(type:` on that name.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "Packages"
LOGGER_BINDING = re.compile(r"\b(?:let|var)\s+(\w+)\s*(?::\s*(?:os\.)?Logger\b[^=\n]*)?=\s*(?:os\.)?Logger\s*\(")
LOGGER_TYPED = re.compile(r"\b(?:let|var)\s+(\w+)\s*:\s*(?:os\.)?Logger\b")


def offenders(text: str) -> list[tuple[int, str]]:
    names = set(LOGGER_BINDING.findall(text)) | set(LOGGER_TYPED.findall(text))
    if not names:
        return []
    call = re.compile(r"\b(?:" + "|".join(map(re.escape, sorted(names))) + r")\s*\.\s*isEnabled\s*\(\s*type\s*:")
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        code = line.split("//", 1)[0]
        if call.search(code):
            found.append((number, line.strip()))
    return found


def scan(root: Path = SOURCES) -> list[str]:
    out = []
    for path in sorted(root.rglob("*.swift")):
        if "/Sources/" not in path.as_posix():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        for number, line in offenders(text):
            out.append(f"{path.relative_to(ROOT)}:{number}: {line}")
    return out


class FloorSymbolTests(unittest.TestCase):
    def test_logger_is_enabled_is_caught(self) -> None:
        text = 'static let logger = Logger(subsystem: "s", category: "c")\nvar on: Bool { logger.isEnabled(type: .debug) }\n'
        self.assertEqual([n for n, _ in offenders(text)], [2])

    def test_oslog_is_enabled_passes(self) -> None:
        text = ('static let logger = Logger(subsystem: "s", category: "c")\n'
                'private static let log = OSLog(subsystem: "s", category: "c")\n'
                'var on: Bool { log.isEnabled(type: .debug) }\n')
        self.assertEqual(offenders(text), [])

    def test_no_source_calls_logger_is_enabled(self) -> None:
        found = scan()
        self.assertEqual(found, [], "Logger.isEnabled(type:) links a macOS 27-only symbol at the macOS 14 floor; "
                                    "use OSLog(subsystem:category:).isEnabled(type:):\n" + "\n".join(found))


if __name__ == "__main__":
    sys.exit(unittest.main())
