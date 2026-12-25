#!/usr/bin/env python3
"""Fail on raw key-value coding in CmuxNext's Swift sources; use CheckedKVC (CmuxNextCompat).

A `setValue(_:forKey:)` or `value(forKey:)` (or `forKeyPath:`) whose key the object's KVC cannot resolve
raises NSUnknownKeyException, which Swift cannot catch: the app dies. Private WebKit and AppKit keys are
the usual case, and a hand-written `responds(to:)` guard is easy to get wrong: `_addsVisitedLinks` was
guarded by `_setAddsVisitedLinks:`, but KVC looks for `set_addsVisitedLinks:`, so every agent-driven
WebKit tab crashed Nightly (manaflow-ai/cmux#65913). CheckedKVC checks the exact selectors KVC searches.

A `// crash-allow:` does not waive a hit here (the crashing line carried one). Only CheckedKVC.swift and
the ALLOWED entries below pass: each is a reviewed path, its hit count and why it cannot raise.

Usage: check-raw-kvc.py [package-root]   (default: <repo>/Packages/macOS/CmuxNext)
"""
from __future__ import annotations

import os
import re
import subprocess
import sys

KVC = re.compile(r"(?<!CheckedKVC\.)\b(?:setValue|value)\((?:[^()]|\([^()]*\))*?\bforKey(?:Path)?:")
HELPER = "Sources/CmuxNextCompat/CheckedKVC.swift"
# path (relative to the package root) -> (hits, reason)
CALAYER = ("CALayer (and its presentation layer) is a KVC container class: it accepts any key or key path "
           "and never raises (Core Animation Programming Guide, Key-Value Coding Extensions).")
ALLOWED = {
    "Sources/CmuxNextDesign/BackdropTextureRenderer.swift": (
        6, "CIFilter input keys: set(_:_:on:) checks filter.inputKeys first; the rest are the kCIInput* keys "
           "of built-in filters that declare them (CIFilter inputs are not KVC accessor methods)."),
    "Sources/CmuxNextAgentCursor/AgentCursorLayerHost.swift": (1, CALAYER),
    "Sources/CmuxNextDesign/DropOutlineRing.swift": (1, CALAYER),
    "Sources/CmuxNextPalette/PaletteFieldBlurView.swift": (
        4, "CAFilter stores any input key in its own setValue:forKey: and never raises (probed with an unknown key; "
           "its inputs are not KVC accessor methods, as CIFilter's are not); the backdrop's scale: " + CALAYER),
    "Sources/CmuxNextDesign/Motion/Motion+AppKit.swift": (2, CALAYER),
    "Sources/CmuxNextDesign/Text/TitleFade.swift": (1, CALAYER),
    "Sources/CmuxNextSidebar/Views/SidebarSpacePaging.swift": (2, CALAYER),
    "Sources/CmuxNextSidebar/Views/SidebarView+DebugRows.swift": (1, CALAYER),
}


_STRIP_LINE = re.compile(r'"(?:\\.|[^"\\\n])*(?:(")|\\?$)|//.*', re.M)


def _strip_repl(m: re.Match[str]) -> str:
    if m.group(1):
        return '""'
    return '"' if m.group(0).startswith('"') else ""


def strip_comments(text: str) -> str:
    """Drops `//` comments and string literals' contents, keeping line breaks (so line numbers hold)."""
    if '"' not in text and "//" not in text:
        return text
    return _STRIP_LINE.sub(_strip_repl, text)


def hits(text: str) -> list[int]:
    """1-based line numbers of raw KVC calls in Swift source `text`."""
    if "forKey" not in text or ("setValue(" not in text and "value(" not in text):
        return []
    code = strip_comments(text)
    return [code.count("\n", 0, m.start()) + 1 for m in KVC.finditer(code)]


def violations(root: str, rels: list[str]) -> list[str]:
    failures = []
    for rel in sorted(rels):
        if not rel.endswith(".swift") or rel == HELPER:
            continue
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            continue
        with open(path, "rb") as source:
            raw = source.read()
        if b"forKey" not in raw or (b"setValue(" not in raw and b"value(" not in raw):
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        found = hits(text)
        allowed, _ = ALLOWED.get(rel, (0, ""))
        if len(found) > allowed:
            for line in found:
                failures.append(f"{rel}:{line}: raw KVC (setValue/value forKey:) can raise NSUnknownKeyException; "
                                "use CheckedKVC.set(_:to:on:) / CheckedKVC.get(_:of:)")
    return failures


def tracked_sources(root: str) -> list[str]:
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-z", "--", "Sources"],
                             check=True, capture_output=True).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"check-raw-kvc: refused: {root} is not in a git checkout ({error})", file=sys.stderr)
        sys.exit(2)
    return [p for p in out.split("\0") if p]


def main() -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "..", "..", "Packages", "macOS", "CmuxNext")
    failures = violations(root, tracked_sources(root))
    for failure in failures:
        print("raw-kvc: " + failure)
    if failures:
        print(f"check-raw-kvc: {len(failures)} violation(s). A crash-allow does not waive raw KVC; use CheckedKVC.")
        return 1
    print("check-raw-kvc: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
