#!/usr/bin/env python3
"""An iPhone-only Swift file keeps all its code inside its `#if os(iOS)`.

test-category: guard why=a declaration after an iOS-only file's closing #endif broke the kit's macOS build twice
(#74389, #73887)

Most iPhone files open with `#if os(iOS)` and import SwiftUI or UIKit only inside it, so the macOS and Linux builds
of the same package compile them as empty. A declaration added after the closing `#endif` compiles there with none
of those imports:
- #74389 (a207dc4b) put `extension EnvironmentValues { @Entry var chatPromptSent ... }` after ChatComposer.swift's
  `#endif`: "cannot find type 'EnvironmentValues' in scope" in the kit's macOS `swift test` (cmux-next-ios-kit.yml,
  run 47510666409) and in the Linux package job's Mac fallback for the kit (step d51760ae, 2026-12-05).
- #73887 (29dfd491) did the same with `private struct DeviceRemoveMenu: ViewModifier` in DevicesPage.swift.
The iOS build, the one every iPhone PR runs, compiles both, and since #72470 no PR runs the kit's macOS build, so
both merged. This reads the files instead, on every change to them, in under a second.

The rule: a file whose first directive is `#if os(iOS)` and that imports nothing outside an `#if` block has only
comments, blank lines and other `#if` blocks outside them.
"""
from __future__ import annotations

import json
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Every package that holds iPhone-only files and builds for macOS or Linux too. The app's own targets
# (cmux-next-ios/App, the notification extensions) build for iOS alone.
ROOTS = ("cmux-next-ios/CmuxMobileKit/", "Packages/iOS/", "Packages/Shared/")
# The per-change test plan selects this test for a change under ROOTS through these rules: the tree is too big for
# scripts/ci/focused_tests.py to see the reads itself.
EXTRA = ROOT / "scripts/ci/focused-tests-extra.json"
THIS = "tests/test_ios_only_files_stay_guarded.py"

IOS_ONLY = re.compile(r"#if\s+os\(iOS\)\s*(//.*)?$")
IMPORT = re.compile(r"(@\w+(\([^)]*\))?\s+)*((public|package|internal|fileprivate|private)\s+)?import\b")


def unguarded(lines: list[str]) -> list[tuple[int, str]]:
    """The code lines outside every `#if` block of an iOS-only file that imports nothing outside one, else []."""
    first = next((line.strip() for line in lines if line.strip() and not line.strip().startswith("//")), "")
    if not IOS_ONLY.match(first):
        return []
    depth = 0
    in_block_comment = False
    outside: list[tuple[int, str]] = []
    for number, line in enumerate(lines, 1):
        text = line.strip()
        if in_block_comment:
            in_block_comment = "*/" not in text
            continue
        if text.startswith("/*"):
            in_block_comment = "*/" not in text
            continue
        if re.match(r"#if\b", text):
            depth += 1
        elif text.startswith("#endif"):
            depth -= 1
        elif text.startswith(("#else", "#elseif")) or not text or text.startswith("//"):
            continue
        elif depth == 0:
            outside.append((number, text))
    if any(IMPORT.match(text) for _, text in outside):
        return []
    return outside


def swift_files() -> list[str]:
    out = subprocess.run(["git", "ls-files", "-z", "--", *(f"{r}*.swift" for r in ROOTS)], cwd=ROOT,
                         capture_output=True, text=True, check=True).stdout
    return sorted(p for p in out.split("\0") if p)


class IosOnlyFilesStayGuarded(unittest.TestCase):
    def test_no_ios_only_file_has_code_after_its_guard(self) -> None:
        found = []
        for path in swift_files():
            file = ROOT / path
            if not file.is_file():
                continue
            for number, text in unguarded(file.read_text(encoding="utf-8", errors="replace").splitlines()):
                found.append(f"{path}:{number}: {text[:100]}")
                break
        self.assertEqual(found, [], "code outside the file's `#if os(iOS)`, compiled on macOS and Linux with none of "
                                    "its imports: move it above the closing #endif")

    def test_the_rule_reads_a_file_as_the_compiler_does(self) -> None:
        # #74389's ChatComposer.swift, cut down: the extension after the closing #endif.
        broken = ["#if os(iOS)", "import SwiftUI", "struct A {}", "#endif", "",
                  "/// Doc.", "extension EnvironmentValues {", "    @Entry var x = 1", "}"]
        self.assertEqual(unguarded(broken)[0], (7, "extension EnvironmentValues {"))
        fixed = ["#if os(iOS)", "import SwiftUI", "struct A {}", "", "extension EnvironmentValues {}", "#endif", ""]
        self.assertEqual(unguarded(fixed), [])
        # A second iOS block after the first, a nested block and comments stay inside.
        blocks = ["// Header.", "#if os(iOS)", "import UIKit", "#if DEBUG", "let a = 1", "#endif", "#endif",
                  "/* block", "struct Commented {}", "*/", "#if os(iOS)", "let b = 2", "#else", "let c = 3", "#endif"]
        self.assertEqual(unguarded(blocks), [])
        # An import outside the guard makes the code after it the file's own business: SwiftUI builds on macOS.
        shared = ["#if os(iOS)", "import UIKit", "#endif", "import SwiftUI", "struct Row: View {}"]
        self.assertEqual(unguarded(shared), [])
        # Only a file whose first directive is `#if os(iOS)` is iPhone-only.
        self.assertEqual(unguarded(["#if canImport(UIKit)", "import UIKit", "#endif", "struct A {}"]), [])
        self.assertEqual(unguarded(["import Foundation", "#if os(iOS)", "#endif", "struct A {}"]), [])

    def test_every_change_under_its_roots_runs_it(self) -> None:
        rules = json.loads(EXTRA.read_text(encoding="utf-8"))["rules"]
        selected = {r["prefix"] for r in rules if THIS in r.get("python", [])}
        for root in ROOTS:
            with self.subTest(root=root):
                self.assertTrue(any(root.startswith(prefix) for prefix in selected),
                                f"{EXTRA.relative_to(ROOT)} selects {THIS} for no prefix of {root}")


if __name__ == "__main__":
    unittest.main()
