#!/usr/bin/env python3
"""THEMED-CONTROLS: cmux-next's chrome draws the theme's press and its own controls, never AppKit's system chrome.

Leo (2026-12-10): "one little bug with teh swift icons on the top right. the ellipsis is not themed. this seems like a
common occurnece, so let's see where other oddieis occur". The chat's "..." (a borderless `TitlebarBandButton`) kept
AppKit's default `momentaryPushIn` cell, which paints a system gray square while the button is highlighted (a press,
or the menu it holds open), in every theme. The class: a native control that draws system chrome over the theme.

Findings, in tracked Swift sources (not tests) under Packages/macOS:
  1. A system-chrome control made directly instead of the theme's: `NSPopUpButton(` (ThemedPopUpButton),
     `NSSegmentedControl(`, `NSSearchField(` (ThemedFieldBox), `NSSlider(`, `NSStepper(`, a SwiftUI `Picker(`
     (ThemedPicker) or `.menuStyle(` (ThemedMenu), outside CmuxNextDesign's own themed controls.
  2. The system accent: SwiftUI `.borderedProminent` (use `.cmuxPrimary`) or `controlAccentColor` (a Palette role).
     Leo (2026-12-10) on the Add a Device sheet: "this one is a bit unthemed".
  3. An allowlist entry whose file no longer has the finding, or no longer exists: delete the line, so the list
     only shrinks.

Each finding can also be accepted where it stands with a `// themed-control-allow: <reason>` comment on its line . The allowlist is scripts/cmux-next/themed-controls-allowlist.txt: `path rule  # reason`
per line, rule `system` or `prominent`.

Usage: check-themed-controls.py [repo-root]
Exit 0 clean, 1 with findings (each names the file and line), 2 on a usage error.
"""
from __future__ import annotations

import os
import pathlib
import re
import subprocess
import sys

ALLOWLIST = "scripts/cmux-next/themed-controls-allowlist.txt"
SCOPE = "Packages/macOS"
ALLOW_MARK = "themed-control-allow:"

SYSTEM_CONTROL = re.compile(
    r"(?<![\w.])(?:NSPopUpButton|NSSegmentedControl|NSSearchField|NSSlider|NSStepper)\s*\("
    r"|(?<![\w.])Picker\s*\(|\.menuStyle\s*\("
)
# The system accent (blue on most Macs, whatever the theme) as a fill or a prominent SwiftUI button.
PROMINENT = re.compile(r"\.borderedProminent\b|\bcontrolAccentColor\b")
# The themed controls themselves make the system control they wrap.
THEMED_HOME = re.compile(r"^Packages/macOS/CmuxNext/Sources/CmuxNextDesign/(?:Themed[^/]*|.*Picker[^/]*)\.swift$")


def tracked(root: pathlib.Path) -> list[str]:
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "--", SCOPE],
                             check=True, capture_output=True, text=True).stdout
    except (subprocess.CalledProcessError, FileNotFoundError) as error:
        print(f"check-themed-controls: cannot list files: {error}", file=sys.stderr)
        sys.exit(2)
    return [line for line in out.splitlines() if line.endswith(".swift") and "/Tests/" not in line]


_BLOCK_COMMENT_RE = re.compile(r"/\*[\s\S]*?\*/")
_NON_NL_RE = re.compile(r"[^\n]")


def _blank_block_comment(match: re.Match[str]) -> str:
    s = match.group(0)
    return " " * len(s) if "\n" not in s else _NON_NL_RE.sub(" ", s)


def code_lines(text: str) -> list[str]:
    """The file's lines with comments blanked (a doc comment that names a control is not one), one per source line."""
    if "/*" in text:
        text = _BLOCK_COMMENT_RE.sub(_blank_block_comment, text)
    return [line.split("//", 1)[0] if "//" in line else line for line in text.split("\n")]


_SYSTEM_NEEDLES_B = (
    b"NSPopUpButton", b"NSSegmentedControl", b"NSSearchField",
    b"NSSlider", b"NSStepper", b"Picker", b".menuStyle",
)
_PROMINENT_NEEDLES_B = (b".borderedProminent", b"controlAccentColor")
_ALL_NEEDLES_S = tuple(n.decode("ascii") for n in (*_SYSTEM_NEEDLES_B, *_PROMINENT_NEEDLES_B))


def _has_system_b(raw_b: bytes) -> bool:
    return (
        b"NSPopUpButton" in raw_b
        or b"NSSegmentedControl" in raw_b
        or b"NSSearchField" in raw_b
        or b"NSSlider" in raw_b
        or b"NSStepper" in raw_b
        or b"Picker" in raw_b
        or b".menuStyle" in raw_b
    )


def _has_prominent_b(raw_b: bytes) -> bool:
    return b".borderedProminent" in raw_b or b"controlAccentColor" in raw_b


def _git_grep_candidates(root: pathlib.Path) -> list[str] | None:
    """Use multi-threaded C `git grep -a -l -F -z` over tracked Swift files to skip ~99% of files unread."""
    cmd = ["git", "-c", "core.quotePath=false", "-C", str(root), "grep", "-a", "-l", "-F", "-z"]
    for needle in _ALL_NEEDLES_S:
        cmd.extend(["-e", needle])
    cmd.extend(["--", f"{SCOPE}/*.swift"])
    try:
        proc = subprocess.run(cmd, capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode not in (0, 1):
        return None
    if not proc.stdout:
        return []
    paths = [
        line
        for line in proc.stdout.decode("utf-8", errors="surrogateescape").split("\0")
        if line and line.endswith(".swift") and "/Tests/" not in line
    ]
    paths.sort()
    return paths


def hits(root: pathlib.Path) -> dict[tuple[str, str], list[int]]:
    found: dict[tuple[str, str], list[int]] = {}
    root_str = str(root)
    candidates = _git_grep_candidates(root)
    if candidates is None:
        candidates = tracked(root)
    for path in candidates:
        if THEMED_HOME.match(path):
            continue
        full = os.path.join(root_str, path)
        if not os.path.isfile(full):
            continue
        with open(full, "rb") as handle:
            raw_b = handle.read()
        has_system = _has_system_b(raw_b)
        has_prominent = _has_prominent_b(raw_b)
        if not has_system and not has_prominent:
            continue
        raw = raw_b.decode("utf-8", errors="replace")
        if "\r" in raw:
            raw = raw.replace("\r\n", "\n").replace("\r", "\n")
        raw_lines = raw.split("\n")
        lines = code_lines(raw)
        if has_system:
            system = [n for n, line in enumerate(lines, 1)
                      if SYSTEM_CONTROL.search(line) and ALLOW_MARK not in raw_lines[n - 1]]
            if system:
                found[(path, "system")] = system
        if has_prominent:
            prominent = [n for n, line in enumerate(lines, 1)
                         if PROMINENT.search(line) and ALLOW_MARK not in raw_lines[n - 1]]
            if prominent:
                found[(path, "prominent")] = prominent
    return found


def allowlist(root: pathlib.Path) -> list[tuple[str, str]]:
    path = root / ALLOWLIST
    if not path.is_file():
        return []
    entries = []
    for line in path.read_text(encoding="utf-8").splitlines():
        fields = line.split("#", 1)[0].split()
        if len(fields) == 2:
            entries.append((fields[0], fields[1]))
        elif fields:
            print(f"{ALLOWLIST}: malformed line (want `path rule  # reason`): {line}", file=sys.stderr)
            sys.exit(2)
    return entries


HOW = {
    "prominent": "the system accent (`.borderedProminent`, `controlAccentColor`); use `.buttonStyle(.cmuxPrimary)` or a "
                 "Palette role (the theme's ink)",
    "system": "a system-chrome control; use the theme's (ThemedPopUpButton, ThemedFieldBox, ThemedPicker, ThemedMenu) "
              "or mark the line `// themed-control-allow: <reason>`",
}


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        print(__doc__, file=sys.stderr)
        return 2
    root = pathlib.Path(argv[1] if len(argv) == 2 else ".").resolve()
    found = hits(root)
    allowed = allowlist(root)
    findings: list[str] = []
    for (path, rule), lines in sorted(found.items()):
        if (path, rule) in allowed:
            continue
        for line in lines:
            findings.append(f"{path}:{line}: {HOW[rule]}")
    for entry in allowed:
        if entry not in found:
            findings.append(f"{ALLOWLIST}: {entry[0]} {entry[1]} has no such finding (or is gone); delete the line")
    for finding in findings:
        print(finding, file=sys.stderr)
    if findings:
        print(f"check-themed-controls: {len(findings)} finding(s)", file=sys.stderr)
        return 1
    print(f"check-themed-controls: ok ({len(allowed)} allowlisted, shrinking)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
