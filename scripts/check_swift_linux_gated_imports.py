#!/usr/bin/env python3
"""Linux-listed Swift packages: a module used outside every `#if` is imported outside every `#if`.

A test file that imports Testing (or the package under test) only inside `#if canImport(QuartzCore)`
and then declares a `@Suite` after the `#endif` compiles on macOS, where the gate is true, and fails
on Linux with "unknown attribute 'Suite'" (CmuxAgentCursor, #63085 -> base red on "Swift packages on
Linux", run 48708410933). The Linux job runs after the merge, behind a fleet queue, so this static
check names the file in seconds instead.

Reads scripts/ci/swift-linux-packages.txt and checks every .swift file under each listed package.
Usage: check_swift_linux_gated_imports.py [REPO_ROOT]. Exit 1 with one line per finding.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

LIST = "scripts/ci/swift-linux-packages.txt"
IMPORT = re.compile(r"^\s*(?:@testable\s+|@_exported\s+|@preconcurrency\s+)*import\s+(?:(?:struct|class|enum|protocol|func|var|typealias)\s+)?([A-Za-z_][A-Za-z0-9_]*)")
# Uses that need a module: Testing's attributes and macros; XCTest's base class.
USES = {
    "Testing": re.compile(r"@Suite\b|@Test\b|#expect\b|#require\b"),
    "XCTest": re.compile(r"\bXCTestCase\b|\bXCTAssert"),
}


def scan(text: str) -> list[tuple[int, str]]:
    """(line, module) for each use outside every #if whose module is imported only inside one."""
    depth = 0
    top: set[str] = set()
    gated: set[str] = set()
    uses: list[tuple[int, str]] = []
    in_block_comment = False
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw
        if in_block_comment:
            if "*/" not in line:
                continue
            line = line.split("*/", 1)[1]
            in_block_comment = False
        if "/*" in line and "*/" not in line.split("/*", 1)[1]:
            in_block_comment = True
            line = line.split("/*", 1)[0]
        line = line.split("//", 1)[0]
        stripped = line.strip()
        if stripped.startswith("#if"):
            depth += 1
            continue
        if stripped.startswith("#endif"):
            depth = max(0, depth - 1)
            continue
        match = IMPORT.match(line)
        if match:
            (top if depth == 0 else gated).add(match.group(1))
            continue
        if depth == 0:
            for module, pattern in USES.items():
                if pattern.search(line):
                    uses.append((number, module))
    return [(n, m) for n, m in uses if m in gated and m not in top]


def packages(root: Path) -> list[Path]:
    out = []
    for raw in (root / LIST).read_text().splitlines():
        line = raw.strip()
        if line and not line.startswith("#"):
            out.append(root / line.split()[0])
    return out


def main(argv: list[str]) -> int:
    root = Path(argv[1] if len(argv) > 1 else ".").resolve()
    findings = []
    for package in packages(root):
        for path in sorted(package.rglob("*.swift")):
            if ".build" in path.parts:
                continue
            seen = set()
            for number, module in scan(path.read_text(errors="replace")):
                if module in seen:
                    continue
                seen.add(module)
                findings.append(
                    f"{path.relative_to(root)}:{number}: uses {module} outside every #if, but imports it only "
                    f"inside one: Linux builds this package ({LIST}) and fails there; import {module} outside the #if"
                )
    for finding in findings:
        print(f"::error::{finding}")
    if findings:
        return 1
    print(f"swift linux gated imports: ok ({len(packages(root))} packages)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
