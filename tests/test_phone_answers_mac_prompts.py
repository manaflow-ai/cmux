#!/usr/bin/env python3
"""No phone action waits for a click on the Mac: every Mac prompt says how the phone gets past it.

test-category: guard why=a Mac-side panel, approval or confirmation that a phone action raises leaves the phone waiting
for someone at the Mac (Screen Sharing's Allow, a share-link consent). macOS's own folder prompts from hostd are covered
by cmux-mobile-host's folder and upload tests, not here: this reads the Mac app's Swift.

Aziz (owner of the iPhone app), 2026-12-19: "the iOS app should have the same full access the Mac app has with regard
to everything": no phone action ever waits for someone to click a permission or approval on the Mac.

The registry is cmux-next-ios/verify/mac-prompts.json. This test reads the Mac app's Swift sources
(Packages/macOS/CmuxNext/Sources) and fails when:

- a file shows a prompt (NSAlert, an open or save panel, a sheet run modally, a confirmation dialog, an approval
  panel) and the registry does not say how the phone gets past it;
- a registry entry names a file that no longer shows a prompt, or a source file that is gone (stale entries hide new
  ones);
- an entry is `phone-answers` or `approved-phone-allowed` and a phone-side symbol it names is gone from its file (the
  phone lost the path that answered it);
- an entry is a `gap` with no follow-up named.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REGISTRY = ROOT / "cmux-next-ios/verify/mac-prompts.json"
MAC_SOURCES = "Packages/macOS/CmuxNext/Sources/"
PROMPT = re.compile(
    r"NSAlert\(|\.runModal\(|beginSheetModal|\.confirmationDialog\(|ApprovalPanel\b|NSOpenPanel\(|NSSavePanel\("
)
FILE_STATES = {"mac-gesture", "path-argument", "phone-answers", "approved-phone-allowed"}
FLOW_STATES = FILE_STATES | {"no-prompt", "mac-by-design", "gap"}
# States that promise a phone-side path; its symbols must stay in the files named.
PHONE_PATH_STATES = {"phone-answers", "approved-phone-allowed"}


def strip_comments(source: str) -> str:
    """Swift source without comments: a comment shows nothing."""
    source = re.sub(r"/\*.*?\*/", "", source, flags=re.S)
    return re.sub(r"//[^\n]*", "", source)


def prompt_files() -> set[str]:
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--", f"{MAC_SOURCES}*.swift"],
        cwd=ROOT, check=True, capture_output=True,
    ).stdout.decode().split("\0")
    found = set()
    for rel in filter(None, listed):
        path = ROOT / rel
        if not path.is_file():
            continue
        if PROMPT.search(strip_comments(path.read_text(errors="replace"))):
            found.add(rel)
    return found


def symbol_present(spec: str) -> str | None:
    """`path#symbol`: None when the symbol is in the file, else why not."""
    rel, _, symbol = spec.partition("#")
    if not symbol:
        return f"{spec}: name a symbol as path#symbol"
    path = ROOT / rel
    if not path.is_file():
        return f"{rel}: missing"
    if symbol not in path.read_text(errors="replace"):
        return f"{rel}: no longer has {symbol!r}"
    return None


class PhoneAnswersMacPrompts(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.registry = json.loads(REGISTRY.read_text())

    def test_every_mac_prompt_is_listed(self) -> None:
        listed = {entry["file"] for entry in self.registry["files"]}
        missing = sorted(prompt_files() - listed)
        self.assertEqual(missing, [], "a Mac file shows a prompt with no phone answer in " + str(REGISTRY.relative_to(ROOT))
                         + ": add it with how the phone gets past it (see the file's about)")

    def test_no_stale_entries(self) -> None:
        stale = sorted({entry["file"] for entry in self.registry["files"]} - prompt_files())
        self.assertEqual(stale, [], "these entries no longer show a prompt; remove them")
        gone = [flow["source"] for flow in self.registry["flows"] if not (ROOT / flow["source"]).exists()]
        self.assertEqual(gone, [], "flow sources that no longer exist")

    def test_entries_are_complete(self) -> None:
        problems = []
        for entry in self.registry["files"]:
            if entry["phone"] not in FILE_STATES:
                problems.append(f"{entry['file']}: phone {entry['phone']!r} is not one of {sorted(FILE_STATES)}")
            if len(entry.get("why", "").split()) < 8:
                problems.append(f"{entry['file']}: why needs a sentence")
        for flow in self.registry["flows"]:
            if flow["phone"] not in FLOW_STATES:
                problems.append(f"{flow['name']}: phone {flow['phone']!r} is not one of {sorted(FLOW_STATES)}")
            if len(flow.get("why", "").split()) < 8:
                problems.append(f"{flow['name']}: why needs a sentence")
            if flow["phone"] == "gap" and not flow.get("follow_up"):
                problems.append(f"{flow['name']}: a gap names its follow_up")
        self.assertEqual(problems, [])

    def test_phone_side_paths_still_exist(self) -> None:
        problems = []
        for item in self.registry["files"] + self.registry["flows"]:
            if item["phone"] in PHONE_PATH_STATES:
                for spec in item.get("phone_side", []):
                    if (why := symbol_present(spec)) is not None:
                        problems.append(f"{item.get('file') or item['name']}: {why}")
        self.assertEqual(problems, [], "the phone lost a path that answered a Mac prompt")

    def test_pattern_catches_each_kind(self) -> None:
        for line in ("let alert = NSAlert()", "panel.runModal()", "panel.beginSheetModal(for: window)",
                     ".confirmationDialog(\"Close?\", isPresented: $ask)", "MacScreenApprovalPanel.show(request)",
                     "let panel = NSOpenPanel()", "let panel = NSSavePanel()"):
            self.assertIsNotNone(PROMPT.search(line), line)
        self.assertIsNone(PROMPT.search(strip_comments("// NSAlert() in a comment shows nothing")))


if __name__ == "__main__":
    sys.exit(unittest.main())
