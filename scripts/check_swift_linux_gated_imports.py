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

import multiprocessing
import os
import re
import sys
import threading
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
    if "#if" not in text or "import" not in text or ("Testing" not in text and "XCTest" not in text):
        return []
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


_GATED_SCAN_CTX: tuple[list[str], str, str, int] | None = None


def _scan_gated_slice(args: tuple[int, int]) -> list[tuple[int, list[str]]]:
    assert _GATED_SCAN_CTX is not None
    start, stride = args
    swift_paths, root_str, root_prefix, prefix_len = _GATED_SCAN_CTX
    out: list[tuple[int, list[str]]] = []
    for pos in range(start, len(swift_paths), stride):
        full = swift_paths[pos]
        with open(full, "rb") as handle:
            raw = handle.read()
        if b"#if" not in raw or b"import" not in raw or (b"Testing" not in raw and b"XCTest" not in raw):
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        rel = full[prefix_len:] if full.startswith(root_prefix) else os.path.relpath(full, root_str)
        seen = set()
        file_findings: list[str] = []
        for number, module in scan(text):
            if module in seen:
                continue
            seen.add(module)
            file_findings.append(
                f"{rel}:{number}: uses {module} outside every #if, but imports it only "
                f"inside one: Linux builds this package ({LIST}) and fails there; import {module} outside the #if"
            )
        if file_findings:
            out.append((pos, file_findings))
    return out


def main(argv: list[str]) -> int:
    root = Path(argv[1] if len(argv) > 1 else ".").resolve()
    pkgs = packages(root)
    root_str = str(root)
    root_prefix = root_str.rstrip(os.sep) + os.sep
    prefix_len = len(root_prefix)
    all_swift: list[str] = []
    for package in pkgs:
        if not package.is_dir():
            continue
        swift_paths: list[str] = []
        stack = [os.fspath(package)]
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name != ".build" and not name.endswith(".xcstrings.d"):
                                    stack.append(entry.path)
                            elif name.endswith(".swift"):
                                swift_paths.append(entry.path)
                        except OSError:
                            pass
            except OSError:
                pass
        swift_paths.sort()
        all_swift.extend(swift_paths)
    global _GATED_SCAN_CTX
    prev_ctx = _GATED_SCAN_CTX
    _GATED_SCAN_CTX = (all_swift, root_str, root_prefix, prefix_len)
    try:
        workers = min(os.cpu_count() or 1, 8)
        if (
            len(all_swift) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_gated_slice", None) is _scan_gated_slice
        ):
            slices = [(w, workers) for w in range(workers)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_gated_slice, slices)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_gated_slice((0, 1))]
        else:
            parts = [_scan_gated_slice((0, 1))]
    finally:
        _GATED_SCAN_CTX = prev_ctx
    ordered = [entry for part in parts for entry in part]
    ordered.sort(key=lambda entry: entry[0])
    findings = [finding for _, file_findings in ordered for finding in file_findings]
    for finding in findings:
        print(f"::error::{finding}")
    if findings:
        return 1
    print(f"swift linux gated imports: ok ({len(pkgs)} packages)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
