#!/usr/bin/env python3
"""CI ratchet: pure Swift model/math/state/store/plan/rules/schedule files under CmuxMobileKit/Sources/
must not import SwiftUI, UIKit, or AppKit.

Why: importing SwiftUI or UIKit in a pure logic file defeats `land_judge/rules/ios_tier.py`'s `draws_nothing`
check (forcing slow simulator `Visual-diff:` runs on pure logic changes) and locks tests out of fast macOS
`swift test`. Keep the pure logic in a Foundation/CoreGraphics/Observation-only file and put SwiftUI/UIKit
bindings in a sibling view/extension file.

`LEGACY_UI_IMPORTS` is a strict shrinking ratchet: any new pure-named file with a UI import fails, and any
listed legacy file that no longer imports a UI framework (or was removed) also fails until removed from the
allowlist.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCES_REL = Path("cmux-next-ios/CmuxMobileKit/Sources")

PURE_FILENAME_RE = re.compile(r"(?:Model|Math|State|Store|Plan|Rules|Schedule)\.swift$")
UI_IMPORT_RE = re.compile(
    r"^\s*(?:@\w+\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+"
    r"(?:\w+\s+)?(?:SwiftUI|UIKit|AppKit)\b",
    re.MULTILINE,
)

# Existing legacy files that predate this ratchet. Never add new entries here; remove entries as they are split.
LEGACY_UI_IMPORTS: frozenset[str] = frozenset({
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign/ElapsedTextSchedule.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDiff/DiffRenderModel.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/ConnectMacArtSchedule.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/PermissionsOnboardingModel.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShareUI/ShareSheetModel.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ShellModel.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/Screen/TerminalModel.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileWorkspaces/OfflineMacEmptyState.swift",
})


def check(root: Path = ROOT, legacy: frozenset[str] = LEGACY_UI_IMPORTS) -> list[str]:
    """Return a list of ratchet errors for ROOT (empty list means clean)."""
    sources = root / SOURCES_REL
    if not sources.is_dir():
        return [f"missing sources directory: {sources}"]

    found: set[str] = set()
    for path in sorted(sources.rglob("*.swift")):
        if not PURE_FILENAME_RE.search(path.name):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if UI_IMPORT_RE.search(text):
            found.add(path.relative_to(root).as_posix())

    problems: list[str] = []
    for rel in sorted(found - legacy):
        problems.append(
            f"NEW UI import in pure-named file: {rel} — keep SwiftUI/UIKit/AppKit out of "
            "*Model/*Math/*State/*Store/*Plan/*Rules/*Schedule.swift (split UI bindings into a sibling View/UI file)"
        )
    for rel in sorted(legacy - found):
        problems.append(
            f"STALE LEGACY_UI_IMPORTS entry: {rel} — remove it from LEGACY_UI_IMPORTS in "
            "cmux-next-ios/scripts/check_ios_pure_imports.py to tighten the ratchet"
        )
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args(argv)
    problems = check(args.root)
    for problem in problems:
        print(problem, file=sys.stderr)
    if problems:
        print(f"check_ios_pure_imports: FAIL ({len(problems)} problem(s))", file=sys.stderr)
        return 1
    print(f"check_ios_pure_imports: OK (legacy allowlist: {len(LEGACY_UI_IMPORTS)})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
