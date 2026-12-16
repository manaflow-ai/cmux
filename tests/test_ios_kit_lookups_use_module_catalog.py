#!/usr/bin/env python3
"""A CmuxMobileKit module with its own string catalog looks its literals up there, not in the app's.

`String(localized: "Devices")`, `Text("Devices")` and `Button("Done")` resolve in `Bundle.main` unless told otherwise, and the
iPhone app target has no string catalog, so in a package they stay English on every phone however well the
package's own catalog is translated (2026-12-16: Settings, Chief, the Workspaces list and the New Workspace
panel all read English on a German phone). In a module with a catalog, each must pass `bundle: .module`.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "cmux-next-ios" / "CmuxMobileKit" / "Sources"

# A literal key with nothing after it: `String(localized: "Devices")`, `Text("Devices")`.
BARE = (
    re.compile(r'String\(localized: "(?:[^"\\]|\\.)*"\)'),
    re.compile(r'(?<![A-Za-z.])Text\("(?:[^"\\]|\\.)*"\)'),
    # A literal title is a LocalizedStringKey, looked up in Bundle.main; these take a String instead
    # (`Button(String(localized: "Done", bundle: .module))`). Section and Menu are left out: modules
    # declare nested types of those names.
    re.compile(r'(?<![A-Za-z.])(?:Button|Toggle|Label|Picker|LabeledContent)\("(?:[^"\\]|\\.)*"(?=[,)])'),
    # The same for the design system's buttons, whose key initializers resolve in Bundle.main too;
    # their String initializers draw text already looked up. A name in backticks is a doc comment.
    re.compile(r'(?<![A-Za-z.`])(?:PrimaryCapsule|SecondaryCapsule|TextCTA)\("(?:[^"\\]|\\.)*"(?=[,)])'),
    # VoiceOver's words: a literal label, hint or value is a LocalizedStringKey looked up in Bundle.main
    # too, so a German phone heard "Jump to bottom" (pass `Text("…", bundle: .module)`).
    re.compile(r'\.accessibility(?:Label|Hint|Value)\("(?:[^"\\]|\\.)*"\)'),
)


def bare_lookups(text: str) -> list[str]:
    """Every literal lookup in `text` that names no bundle."""
    return [match.group(0) for pattern in BARE for match in pattern.finditer(text)]


def findings(sources: Path) -> list[str]:
    """`path:line: lookup` for each bare lookup in a module that has a catalog."""
    out: list[str] = []
    for module in sorted(p for p in sources.iterdir() if p.is_dir()):
        if not any(module.rglob("*.xcstrings")):
            continue
        for path in sorted(module.rglob("*.swift")):
            text = path.read_text(encoding="utf-8")
            for lookup in bare_lookups(text):
                line = text[: text.index(lookup)].count("\n") + 1
                out.append(f"{path.relative_to(ROOT)}:{line}: {lookup}")
    return out


def test_patterns() -> None:
    assert bare_lookups('Text("Devices")') == ['Text("Devices")']
    assert bare_lookups('String(localized: "On \\(name)")') == ['String(localized: "On \\(name)")']
    assert bare_lookups('Text("Devices", bundle: .module)') == []
    assert bare_lookups('String(localized: "a", defaultValue: "A", bundle: .module)') == []
    assert bare_lookups('Text(verbatim: "x")') == []
    assert bare_lookups('label.Text("x")') == []
    assert bare_lookups('Button("Done") { }') == ['Button("Done"']
    assert bare_lookups('Label("Copy", systemImage: "doc")') == ['Label("Copy"']
    assert bare_lookups('Button(String(localized: "Done", bundle: .module)) { }') == []
    assert bare_lookups('UIButton("x")') == []
    assert bare_lookups('PrimaryCapsule("Done") { }') == ['PrimaryCapsule("Done"']
    assert bare_lookups('TextCTA("Not now", action: next)') == ['TextCTA("Not now"']
    assert bare_lookups('PrimaryCapsule(String(localized: "Done", bundle: .module)) { }') == []
    assert bare_lookups('/// `PrimaryCapsule("Continue")` and') == []
    assert bare_lookups('.accessibilityLabel("Jump to top")') == ['.accessibilityLabel("Jump to top")']
    assert bare_lookups('.accessibilityHint("Opens it")') == ['.accessibilityHint("Opens it")']
    assert bare_lookups('.accessibilityLabel(Text("Jump to top", bundle: .module))') == []
    assert bare_lookups('.accessibilityLabel(spoken)') == []


def main() -> int:
    test_patterns()
    found = findings(SOURCES)
    if found:
        print("FAIL: literal lookups that skip the module's own catalog (pass bundle: .module):")
        for line in found:
            print(f"  {line}")
        return 1
    print("PASS: every literal lookup in a CmuxMobileKit module with a catalog names its bundle")
    return 0


if __name__ == "__main__":
    sys.exit(main())
