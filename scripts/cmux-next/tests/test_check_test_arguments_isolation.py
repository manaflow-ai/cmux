#!/usr/bin/env python3
"""check-test-arguments-isolation.py: the cmux#67167 shape is a hit; its cmux#67885 fix and the legal shapes are not."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import textwrap
from pathlib import Path

CHECK = Path(__file__).resolve().parents[1] / "check-test-arguments-isolation.py"

MANIFEST = """// swift-tools-version: 6.2
import PackageDescription
let uiSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .defaultIsolation(MainActor.self),
]
let package = Package(name: "P", targets: [
    .testTarget(name: "MainTests", dependencies: [], swiftSettings: uiSwiftSettings),
    .testTarget(name: "PlainTests", dependencies: []),
    .testTarget(name: "FiveTests", dependencies: [], swiftSettings: [.swiftLanguageMode(.v5), .defaultIsolation(MainActor.self)]),
])
"""

CASES = {
    # cmux#67167 at 12:24Z: an explicit @MainActor suite, plain statics.
    ("PlainTests", "explicit main actor, bare names"): ("""
        @MainActor @Suite struct T {
            static let a = 1
            static let b = 2
            @Test(arguments: [a, b]) func f(_ x: Int) {}
        }""", 2),
    # cmux#67885: the same statics declared nonisolated.
    ("PlainTests", "nonisolated statics"): ("""
        @MainActor @Suite struct T {
            nonisolated static let a = 1
            @Test(arguments: [a]) func f(_ x: Int) {}
        }""", 0),
    # Default isolation makes an unmarked suite main-actor.
    ("MainTests", "default main actor, Self.name"): ("""
        struct T {
            static let cases = [1, 2]
            @Test(arguments: Self.cases) func f(_ x: Int) {}
        }""", 1),
    ("MainTests", "file-scope let in a main-actor target"): ("""
        let widths = [1.0, 2.0]
        struct T { @Test(arguments: widths) func f(_ x: Double) {} }""", 1),
    ("MainTests", "nonisolated type"): ("""
        nonisolated struct T {
            static let cases = [1]
            @Test(arguments: cases) func f(_ x: Int) {}
        }""", 0),
    # Without default isolation, a plain struct's statics are nonisolated.
    ("PlainTests", "no default isolation"): ("""
        struct T {
            static let cases = [1]
            @Test(arguments: cases) func f(_ x: Int) {}
        }""", 0),
    # Swift 5 mode warns and compiles.
    ("FiveTests", "swift 5 mode"): ("""
        @MainActor struct T {
            static let cases = [1]
            @Test(arguments: cases) func f(_ x: Int) {}
        }""", 0),
    # Literals, enum cases, names in comments or strings, and names it cannot resolve are not judged.
    ("MainTests", "literals and unresolved names"): ("""
        struct T {
            static let unused = 0
            // @Test(arguments: [unused])
            @Test("arguments: [unused]", arguments: [1, 2], [Mode.a]) func f(_ x: Int, _ m: Mode) {}
            @Test(arguments: Other.cases) func g(_ x: Int) {}
        }""", 0),
    # A local inside a function body named like an argument is not the static.
    ("PlainTests", "type-qualified static"): ("""
        @MainActor enum Fixtures { static let all = [1] }
        struct T { @Test(arguments: Fixtures.all) func f(_ x: Int) {} }""", 1),
}


def run(root: Path, *files: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, "-I", str(CHECK), "--root", str(root), *files],
                          capture_output=True, text=True, check=False)


def main() -> int:
    failures = []
    for (target, label), (src, want) in CASES.items():
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages/Shared/P"
            (pkg / "Tests" / target).mkdir(parents=True)
            (pkg / "Package.swift").write_text(MANIFEST)
            (pkg / "Tests" / target / "T.swift").write_text("import Testing\n" + textwrap.dedent(src) + "\n")
            got = run(root)
            hits = [line for line in got.stdout.splitlines() if line]
            if len(hits) != want or got.returncode != (1 if want else 0):
                failures.append(f"{label}: want {want} hit(s), got {len(hits)} (exit {got.returncode}): {got.stdout}{got.stderr}")
    for f in failures:
        print("FAIL", f)
    if not failures:
        print(f"check-test-arguments-isolation: {len(CASES)} cases ok")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
