#!/usr/bin/env python3
"""An iPhone-only Swift file keeps all its code inside its `#if os(iOS)`, and UIKit is imported only inside one.

test-category: guard why=a declaration after an iOS-only file's closing #endif (#74389, #73887), an unguarded
`import UIKit` (#73992, #74994) and portable code naming an iOS-only type (#74907, #74975) broke the kit's macOS build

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
- #74907 (1400ef86) wrote WorkspacesList+MacStarting.swift, an extension of the iOS-only WorkspacesList, with no
  guard ("cannot find type 'WorkspacesList' in scope", step 08182d65), and #74975 (28eeb08a) called ObservationWait,
  declared only inside LiveCoordinator+PushReply.swift's `#if os(iOS)`, from portable LiveKeyedCreation.swift.
The iOS build, the one every iPhone PR runs, compiles all of them, and since #72470 no PR runs the kit's macOS
build, so they merged. This reads the files instead, on every change to them, in a second or two.

The rules, for the files of a SwiftPM target (a package's Sources/ or Tests/):
- a file whose first directive is `#if os(iOS)` and that imports nothing outside an `#if` block has only comments,
  blank lines and other `#if` blocks outside them;
- `import UIKit` sits inside an `#if` block;
- code outside every `#if` block names no type its own target declares only inside `#if os(iOS)` (or
  `canImport(UIKit)`). String literals, comments and a file's own generic parameters are not names.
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


IOS_CONDITION = re.compile(r"os\(iOS\)|canImport\(UIKit\)")
# Top-level declarations only (column 0): a nested type is named through its parent.
DECLARATION = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private|open|final|"
                         r"nonisolated|indirect)\s+)*(?:struct|class|enum|protocol|actor)\s+([A-Z]\w*)")
GENERIC = re.compile(r"<\s*([A-Z]\w*)\s*[:,>]")
# A name after a dot is a member (`AgentQuestion.Item`), not a top-level type.
NAME = re.compile(r"(?<![.\w])[A-Z]\w*\b")


def code_lines(lines: list[str]) -> list[tuple[int, str, bool]]:
    """(line number, code, inside an iOS block) for every line that is not a directive: string literals (one-line
    and multi-line) and comments blanked. A block whose condition names iOS counts as iOS up to its #else."""
    stack: list[bool] = []
    out: list[tuple[int, str, bool]] = []
    in_string = in_comment = False
    for number, line in enumerate(lines, 1):
        text = line.strip()
        if not in_string and not in_comment and text.startswith("#"):
            if re.match(r"#if\b", text):
                # `canImport(UIKit) || canImport(AppKit)` builds on the Mac too.
                stack.append(bool(IOS_CONDITION.search(text)) and "!" not in text and "||" not in text)
            elif text.startswith(("#else", "#elseif")) and stack:
                stack[-1] = False
            elif text.startswith("#endif") and stack:
                stack.pop()
            continue
        code = ""
        rest = line
        while rest:
            if in_string:
                end = rest.find('"""')
                if end < 0:
                    rest = ""
                else:
                    in_string, rest = False, rest[end + 3:]
            elif in_comment:
                end = rest.find("*/")
                if end < 0:
                    rest = ""
                else:
                    in_comment, rest = False, rest[end + 2:]
            else:
                m = re.search(r'"""|/\*|//|"', rest)
                if not m:
                    code, rest = code + rest, ""
                elif m.group() == '"""':
                    code, rest, in_string = code + rest[:m.start()], rest[m.end():], True
                elif m.group() == "/*":
                    code, rest, in_comment = code + rest[:m.start()], rest[m.end():], True
                elif m.group() == "//":
                    code, rest = code + rest[:m.start()], ""
                else:
                    close = re.search(r'(?<!\\)"', rest[m.end():])
                    code += rest[:m.start()] + '""'
                    rest = rest[m.end() + close.end():] if close else ""
        # An interpolation can hold string literals of its own; such a line is left out rather than misread.
        out.append((number, "" if "\\(" in line else code, any(stack)))
    return out


def target_of(path: str) -> str | None:
    """The SwiftPM target a Sources/ file belongs to (its folder under Sources/)."""
    head, sep, tail = path.partition("/Sources/")
    return f"{head}/Sources/{tail.split('/')[0]}" if sep and "/" in tail else None


def ios_only_names(files: dict[str, list[str]]) -> dict[str, set[str]]:
    """Per target, the types it declares only inside an iOS block."""
    inside: dict[str, set[str]] = {}
    outside: dict[str, set[str]] = {}
    for path, lines in files.items():
        target = target_of(path)
        if target is None:
            continue
        for _, code, ios in code_lines(lines):
            if m := DECLARATION.match(code):
                (inside if ios else outside).setdefault(target, set()).add(m.group(1))
    return {t: names - outside.get(t, set()) for t, names in inside.items()}


def portable_uses(path: str, lines: list[str], ios_only: set[str]) -> list[tuple[int, str]]:
    """Lines outside every iOS block that name one of `ios_only`."""
    generics = {g for _, code, _ in code_lines(lines) for g in GENERIC.findall(code)}
    names = ios_only - generics
    return [(n, code.strip()) for n, code, ios in code_lines(lines) if not ios and set(NAME.findall(code)) & names]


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

    def test_portable_code_names_no_ios_only_type(self) -> None:
        files = {p: (ROOT / p).read_text(encoding="utf-8", errors="replace").splitlines()
                 for p in swift_files() if (ROOT / p).is_file() and target_of(p)}
        only = ios_only_names(files)
        found = [f"{path}:{n}: {code[:100]}" for path, lines in files.items() if only.get(target_of(path))
                 for n, code in portable_uses(path, lines, only[target_of(path)])]
        self.assertEqual(found, [], "a type its target declares only for iOS, named where macOS and Linux compile: guard "
                                    "the use with `#if os(iOS)`, or move the type out of the guard if it is portable")

    def test_the_type_rule_reads_code_not_strings(self) -> None:
        ios_file = ["#if os(iOS)", "import SwiftUI", "public struct WorkspacesList: View {}",
                    "public final class ObservationWait {}", "#endif"]
        only = ios_only_names({"K/Sources/W/A.swift": ios_file, "K/Sources/W/B.swift": ["struct Open {}"]})
        self.assertEqual(only, {"K/Sources/W": {"WorkspacesList", "ObservationWait"}})
        names = only["K/Sources/W"]
        # #74907's extension and #74975's call, cut down.
        self.assertEqual(portable_uses("K/Sources/W/C.swift", ["import SwiftUI", "extension WorkspacesList {}"], names),
                         [(2, "extension WorkspacesList {}")])
        self.assertEqual(portable_uses("K/Sources/W/D.swift", ["    guard await ObservationWait(r).value else {"], names),
                         [(1, "guard await ObservationWait(r).value else {")])
        # Guarded, in a string, a multi-line string, a comment or a generic parameter: not a use.
        quiet = ["#if os(iOS)", "extension WorkspacesList {}", "#endif", 'let s = "WorkspacesList"', 'let t = """',
                 "    @State var m: WorkspacesList", '    """', "// WorkspacesList", "/* WorkspacesList */",
                 "final class Box<WorkspacesList: AnyObject> { var c: WorkspacesList? }"]
        self.assertEqual(portable_uses("K/Sources/W/E.swift", quiet, names), [])
        # A nested type, a member after a dot and an interpolated string are not uses; `|| canImport(AppKit)` is portable.
        nested = ["#if os(iOS)", "struct Outer {", "    enum CodingKeys {}", "}", "#endif"]
        self.assertEqual(ios_only_names({"K/Sources/W/A.swift": nested}), {"K/Sources/W": {"Outer"}})
        self.assertEqual(portable_uses("K/Sources/W/F.swift", ["let a = Open.WorkspacesList()",
                                                                'let b = "\\(f("x", "WorkspacesList"))"'], names), [])
        self.assertEqual(ios_only_names({"K/Sources/W/A.swift": ["#if canImport(UIKit) || canImport(AppKit)",
                                                                 "final class Tap {}", "#endif"]}), {})
        # A type declared outside a guard too is portable; a `#else` branch is not iOS.
        self.assertEqual(ios_only_names({"K/Sources/W/A.swift": ["#if os(iOS)", "struct T {}", "#else", "struct U {}",
                                                                 "#endif"]}), {"K/Sources/W": {"T"}})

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
