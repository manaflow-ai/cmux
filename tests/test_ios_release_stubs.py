#!/usr/bin/env python3
"""A Release stub of a DEBUG-only iOS type declares every member Release-compiled code uses.

#74637 (I56) compiled audio recording out of iOS Release: ConversationAudioComposer is the real
recorder under `#if DEBUG` and a stub under `#else`. #73941 then called `audioComposer.send()` from
ConversationViewController+Audio.swift outside any `#if DEBUG`. Debug builds (every PR check) had
the member; the Release stub did not, so only the cmux INTERNAL archive saw it, and swiftc crashed
("failed to produce diagnostic for expression") instead of naming it (run 47439494823). No PR job
compiles the iPhone app in Release, so this reads the source instead: for each type declared in
both branches of a DEBUG conditional, every `<property>.<member>` on a property built from that
type, in code a Release build compiles, must be declared in the stub.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Where the iPhone app's Swift lives (the app and the packages it links).
ROOTS = ("Packages/iOS", "Packages/Shared", "cmux-next-ios")
AUDIO = "Packages/iOS/CmuxConversation/Sources/CmuxConversationUI/ConversationViewController+Audio.swift"

TYPE_DECL = re.compile(r"^\s*(?:@\w+\s+)*(?:(?:public|internal|private|fileprivate|open)\s+)?(?:final\s+)?"
                       r"(?:class|struct|enum|actor)\s+(\w+)")
MEMBER_DECL = re.compile(r"\b(?:func|var|let|case)\s+(\w+)")


def debug_only(condition: str, in_else: bool) -> bool:
    """Whether a branch is compiled only when DEBUG is set (so Release leaves it out)."""
    cond = condition.replace(" ", "")
    positive = cond == "DEBUG" or cond.endswith("&&DEBUG") or cond.startswith("DEBUG&&")
    if cond.startswith("!os(iOS)||DEBUG"):  # every macOS build, iOS DEBUG only: still out of iOS Release
        positive = True
    return positive and not in_else


def release_lines(text: str) -> list[tuple[int, str, list[tuple[str, bool]]]]:
    """(line number, line, enclosing #if frames) for each line; frames are (condition, in_else)."""
    out, stack = [], []
    for n, line in enumerate(text.splitlines(), 1):
        s = line.strip()
        if s.startswith("#if "):
            stack.append([s[4:].split("//")[0].strip(), False])
            continue
        if s.startswith("#elseif") and stack:
            stack[-1] = [s[8:].split("//")[0].strip(), False]
            continue
        if s.startswith("#else") and stack:
            stack[-1][1] = True
            continue
        if s.startswith("#endif") and stack:
            stack.pop()
            continue
        out.append((n, line, [tuple(f) for f in stack]))
    return out


def stub_pairs(path: Path) -> dict[str, set[str]]:
    """Types declared under a DEBUG branch and again under its #else: the stub's member names."""
    lines = release_lines(path.read_text(errors="ignore"))
    debug, stubs = set(), {}
    current, depth = None, 0
    for _, line, frames in lines:
        m = TYPE_DECL.match(line)
        if m and frames and "DEBUG" in frames[-1][0]:
            if frames[-1][1]:
                current, depth = m.group(1), 0
                stubs.setdefault(current, set())
            else:
                debug.add(m.group(1))
        if current:
            if depth >= 1 or "{" in line:
                stubs[current].update(MEMBER_DECL.findall(line) if depth == 1 else [])
                if "init(" in line and depth == 1:
                    stubs[current].add("init")
            depth += line.count("{") - line.count("}")
            if depth <= 0 and "}" in line:
                current = None
    return {name: members for name, members in stubs.items() if name in debug}


def sources(base: Path) -> list[Path]:
    return [p for p in base.rglob("*.swift") if "/.build/" not in str(p) and "/verify/" not in str(p)]


def missing_members() -> tuple[dict[str, set[str]], list[str]]:
    found, problems = {}, []
    for root in ROOTS:
        for path in sources(ROOT / root):
            for name, members in stub_pairs(path).items():
                found[name] = members
                # The module's sources: everything under the same Sources/<Target>/ folder.
                parts = path.parts
                module = Path(*parts[: parts.index("Sources") + 2]) if "Sources" in parts else path.parent
                files = sources(module)
                props = set()
                for f in files:
                    props.update(re.findall(rf"\bvar\s+(\w+)\s*(?::\s*{name}\b|=\s*{name}\()", f.read_text(errors="ignore")))
                for f in files:
                    for n, line, frames in release_lines(f.read_text(errors="ignore")):
                        if any(debug_only(c, e) for c, e in frames) or line.strip().startswith("//"):
                            continue
                        for prop in props:
                            for member in re.findall(rf"\b{prop}\??\.(\w+)", line):
                                if member not in members:
                                    problems.append(f"{f.relative_to(ROOT)}:{n}: {prop}.{member} is not in "
                                                    f"{name}'s Release stub ({path.relative_to(ROOT)})")
    return found, problems


class ReleaseStubTests(unittest.TestCase):
    def test_finds_the_audio_composer_stub(self) -> None:
        pairs = stub_pairs(ROOT / AUDIO)
        self.assertIn("ConversationAudioComposer", pairs)
        self.assertTrue({"isActive", "installRecordButton", "cancel"} <= pairs["ConversationAudioComposer"])

    def test_release_code_uses_only_stub_members(self) -> None:
        found, problems = missing_members()
        self.assertIn("ConversationAudioComposer", found)
        self.assertEqual(problems, [], "\n".join(problems))

    def test_a_missing_member_is_reported(self) -> None:
        text = (ROOT / AUDIO).read_text()
        stub_send = "    func send() {}\n"
        self.assertIn(stub_send, text)
        # The stub without send(): what #73941 shipped against.
        broken = text.replace(stub_send, "", 1)
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "Sources/CmuxConversationUI/Audio.swift"
            path.parent.mkdir(parents=True)
            path.write_text(broken)
            self.assertNotIn("send", stub_pairs(path)["ConversationAudioComposer"])

    def test_debug_only_branches(self) -> None:
        self.assertTrue(debug_only("DEBUG", False))
        self.assertFalse(debug_only("DEBUG", True))
        self.assertTrue(debug_only("!os(iOS) || DEBUG", False))
        self.assertFalse(debug_only("canImport(UIKit)", False))
        self.assertFalse(debug_only("!DEBUG", False))


if __name__ == "__main__":
    unittest.main()
