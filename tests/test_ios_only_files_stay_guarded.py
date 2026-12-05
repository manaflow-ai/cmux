#!/usr/bin/env python3
"""An iPhone-only Swift file keeps all its code inside its `#if os(iOS)`, and UIKit is imported only inside one.

test-category: guard why=a declaration after an iOS-only file's closing #endif (#74389, #73887) and an unguarded
`import UIKit` (#73992, #74994) broke the kit's macOS build

Most iPhone files open with `#if os(iOS)` and import SwiftUI or UIKit only inside it, so the macOS and Linux builds
of the same package compile them as empty. A declaration added after the closing `#endif` compiles there with none
of those imports:
- #74389 (a207dc4b) put `extension EnvironmentValues { @Entry var chatPromptSent ... }` after ChatComposer.swift's
  `#endif`: "cannot find type 'EnvironmentValues' in scope" in the kit's macOS `swift test` (cmux-next-ios-kit.yml,
  run 47510666409) and in the Linux package job's Mac fallback for the kit (step d51760ae, 2026-12-05).
- #73887 (29dfd491) did the same with `private struct DeviceRemoveMenu: ViewModifier` in DevicesPage.swift.
- #73992 (255283c9) added `import UIKit` at the top of TerminalTabCardTests.swift and #74994 (d20329ed) at the top
  of WorkspaceOverPageTests.swift: "unable to resolve module dependency: 'UIKit'" in the same macOS build once the
  two above compiled (step ea37a307, 2026-12-05). macOS has SwiftUI but no UIKit.
The iOS build, the one every iPhone PR runs, compiles all four, and since #72470 no PR runs the kit's macOS build,
so they merged. This reads the files instead, on every change to them, in under a second.

The rules, for the files of a SwiftPM target (a package's Sources/ or Tests/):
- a file whose first directive is `#if os(iOS)` and that imports nothing outside an `#if` block has only comments,
  blank lines and other `#if` blocks outside them;
- `import UIKit` sits inside an `#if` block.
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
UIKIT = re.compile(IMPORT.pattern + r"\s*((class|struct|enum|protocol|func|var|let|typealias)\s+)?UIKit\b")


def top_level(lines: list[str]) -> list[tuple[int, str]]:
    """The lines outside every `#if` block, with comments and blank lines left out."""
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
    return outside


def unguarded(lines: list[str]) -> list[tuple[int, str]]:
    """The code lines outside every `#if` block of an iOS-only file that imports nothing outside one, else []."""
    first = next((line.strip() for line in lines if line.strip() and not line.strip().startswith("//")), "")
    if not IOS_ONLY.match(first):
        return []
    outside = top_level(lines)
    if any(IMPORT.match(text) for _, text in outside):
        return []
    return outside


def unguarded_uikit(lines: list[str]) -> list[tuple[int, str]]:
    """`import UIKit` lines outside every `#if` block."""
    return [(n, text) for n, text in top_level(lines) if UIKIT.match(text)]


def swift_files() -> list[str]:
    """The tracked Swift files of a SwiftPM target under ROOTS: under Sources/ or Tests/ of the nearest folder that
    holds a Package.swift (an Xcode demo app's or StoreKit bundle's sources build for iOS alone)."""
    out = subprocess.run(["git", "ls-files", "-z", "--", *(f"{r}*.swift" for r in ROOTS)], cwd=ROOT,
                         capture_output=True, text=True, check=True).stdout
    found = []
    for path in sorted(p for p in out.split("\0") if p):
        parts = Path(path).parts
        for i in range(len(parts) - 1, 0, -1):
            if (ROOT.joinpath(*parts[:i]) / "Package.swift").is_file():
                if parts[i] in ("Sources", "Tests"):
                    found.append(path)
                break
    return found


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

    def test_uikit_is_imported_only_inside_a_guard(self) -> None:
        found = []
        for path in swift_files():
            file = ROOT / path
            if file.is_file():
                found += [f"{path}:{n}: {text}" for n, text in
                          unguarded_uikit(file.read_text(encoding="utf-8", errors="replace").splitlines())]
        self.assertEqual(found, [], "macOS and Linux have no UIKit: put the import, and the code that needs it, in "
                                    "`#if os(iOS)` (or `#if canImport(UIKit)`)")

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
        # #73992's TerminalTabCardTests.swift, cut down, and its fix.
        self.assertEqual(unguarded_uikit(["import Foundation", "import Testing", "import UIKit", "@testable import K"]),
                         [(3, "import UIKit")])
        self.assertEqual(unguarded_uikit(["@preconcurrency import UIKit"]), [(1, "@preconcurrency import UIKit")])
        self.assertEqual(unguarded_uikit(["import Testing", "#if os(iOS)", "import UIKit", "#endif"]), [])
        self.assertEqual(unguarded_uikit(["import UIKitShim", "// import UIKit", "import SwiftUI"]), [])

    def test_only_swiftpm_target_files_are_read(self) -> None:
        files = set(swift_files())
        self.assertIn("cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileTerminalTests/TerminalTabCardTests.swift", files)
        self.assertIn("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ChatComposer.swift", files)
        # CmuxTabsKit's demo is an Xcode app (project.yml), not a target of the package.
        self.assertFalse(any(p.startswith("Packages/iOS/CmuxTabsKit/Demo/") for p in files))

    def test_every_change_under_its_roots_runs_it(self) -> None:
        rules = json.loads(EXTRA.read_text(encoding="utf-8"))["rules"]
        selected = {r["prefix"] for r in rules if THIS in r.get("python", [])}
        for root in ROOTS:
            with self.subTest(root=root):
                self.assertTrue(any(root.startswith(prefix) for prefix in selected),
                                f"{EXTRA.relative_to(ROOT)} selects {THIS} for no prefix of {root}")


if __name__ == "__main__":
    unittest.main()
