#!/usr/bin/env python3
"""Every file CmuxMobileKit's Linux projection compiles imports only modules Linux has.

swift-linux-packages.yml (group ios-kit) builds cmux-next-ios/CmuxMobileKit with CMUX_SWIFTPM_TARGET_LINUX=1. The
manifest keeps a few targets (`linuxModules`), trims some to a source list (`project(...)`) and excludes others, and
swaps the dependencies for a short list of path packages. Each file it still compiles must import only modules Linux
provides: the Swift toolchain's, the projection's own targets, and the path packages' targets. An Apple-only import
(UIKit, SwiftUI, os, OSLog, CryptoKit, Darwin...) or a dropped app target must sit behind a condition that is false
on Linux (`#if canImport(UIKit)`, `#if os(iOS)`, `#if !os(Linux)`), with a Linux branch where the file needs one.
The same goes for Foundation API Linux lacks: URLRequest and friends need `import FoundationNetworking`, and
Darwin-only types (RelativeDateTimeFormatter, ListFormatter, CFNotificationCenter...) need `#if canImport(Darwin)`.

Why a whole-class check: #73277 (2026-12-02) put the iPhone app back to its 2026-11-22 tree and with it removed the
Linux guards later PRs had added; the ios-kit job then died on the first unguarded import, hiding every later one, and
each fix found one file at a time. This lists them all before Linux compiles anything.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "cmux-next-ios" / "CmuxMobileKit"

# Modules a Linux Swift 6.2/6.3 toolchain ships (swift-corelibs-foundation, swift-foundation, swift-testing, ...).
LINUX_TOOLCHAIN = {
    "Swift", "Foundation", "FoundationEssentials", "FoundationInternationalization", "FoundationNetworking",
    "FoundationXML", "Dispatch", "Glibc", "Musl", "Android", "XCTest", "Testing", "Synchronization", "Observation",
    "RegexBuilder", "_Concurrency", "_StringProcessing", "Distributed", "CoreFoundation", "SwiftGlibc",
}
# External URL packages the projection adds (swift-crypto: CryptoKit's API as `Crypto`).
EXTERNAL_PRODUCTS = {"Crypto", "_CryptoExtras"}

IMPORT = re.compile(
    r"^\s*(?:@[A-Za-z_]+(?:\([^)]*\))?\s+)*import\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias)\s+)?"
    r"([A-Za-z_][A-Za-z0-9_]*)"
)
TARGET_NAME = re.compile(r'\.(?:target|testTarget|systemLibrary|executableTarget)\(\s*name:\s*"([^"]+)"')
PATH_DEP = re.compile(r'\.package\(path:\s*"([^"]+)"')
STRINGS = re.compile(r'"([^"]+)"')


def _block(text: str, start: str, open_ch: str = "[", close_ch: str = "]") -> str:
    """The bracketed text right after `start` (first occurrence), brackets balanced."""
    i = text.index(start) + len(start)
    i = text.index(open_ch, i)
    depth = 0
    for j in range(i, len(text)):
        if text[j] == open_ch:
            depth += 1
        elif text[j] == close_ch:
            depth -= 1
            if depth == 0:
                return text[i + 1 : j]
    raise ValueError(f"unbalanced after {start!r}")


def linux_block() -> str:
    manifest = (KIT / "Package.swift").read_text(encoding="utf-8")
    return manifest[manifest.index('environment["CMUX_SWIFTPM_TARGET_LINUX"] == "1"') :]


def linux_modules() -> set[str]:
    return set(STRINGS.findall(_block(linux_block(), "let linuxModules: Set<String> =")))


def path_packages() -> list[Path]:
    block = linux_block()
    deps = _block(block, "package.dependencies =")
    todo = [(KIT / p).resolve() for p in PATH_DEP.findall(deps)]
    seen: set[Path] = set()
    while todo:
        pkg = todo.pop()
        if pkg in seen or not (pkg / "Package.swift").exists():
            continue
        seen.add(pkg)
        todo += [(pkg / p).resolve() for p in PATH_DEP.findall((pkg / "Package.swift").read_text(encoding="utf-8"))]
    return sorted(seen)


def available_modules() -> set[str]:
    # The kit's own targets, and any (a system library) its Linux block declares.
    names = set(LINUX_TOOLCHAIN) | EXTERNAL_PRODUCTS | linux_modules() | set(TARGET_NAME.findall(linux_block()))
    for pkg in path_packages():
        names |= set(TARGET_NAME.findall((pkg / "Package.swift").read_text(encoding="utf-8")))
    return names


def compiled_kit_files() -> list[Path]:
    """The kit's Swift files the Linux projection compiles, as the manifest's Linux block shapes them."""
    block = linux_block()
    modules = linux_modules()
    targets = modules | {m + "Tests" for m in modules}
    projected: dict[str, list[str]] = {}
    for m in re.finditer(r'try project\("([^"]+)",\s*directory:\s*"([^"]+)",\s*sources:\s*\[', block):
        projected[m.group(1)] = STRINGS.findall(_block(block[m.start() :], "sources:"))
    excluded: dict[str, list[str]] = {}
    for m in re.finditer(r'first\(where: \{ \$0\.name == "([^"]+)" \}\) \{\s*\w+\.exclude \+= \[([^\]]*)\]', block):
        excluded.setdefault(m.group(1), []).extend(STRINGS.findall(m.group(2)))
    files: list[Path] = []
    for target in sorted(targets):
        directory = KIT / ("Tests" if target.endswith("Tests") else "Sources") / target
        if not directory.is_dir():
            continue
        if target in projected:
            files += [directory / name for name in projected[target] if (directory / name).is_file()]
            continue
        skip = [directory / name for name in excluded.get(target, [])]
        for source in sorted(directory.rglob("*.swift")):
            if not any(source == s or s in source.parents for s in skip):
                files.append(source)
    return files


def _linux_value(condition: str) -> bool:
    """Whether a `#if` condition holds on Linux. Unknown flags (DEBUG, custom -D) count as set: they may be."""
    expr = condition
    expr = re.sub(r"canImport\(\s*([A-Za-z_][A-Za-z0-9_.]*)[^)]*\)",
                  lambda m: str(m.group(1).split(".")[0] in available_modules_cached()), expr)
    expr = re.sub(r"os\(\s*([A-Za-z]+)\s*\)", lambda m: str(m.group(1) == "Linux"), expr)
    expr = re.sub(r"targetEnvironment\([^)]*\)", "False", expr)
    expr = re.sub(r"(?:arch|compiler|swift|hasFeature|hasAttribute)\([^)]*\)", "True", expr)
    expr = re.sub(r"\b(?!True\b|False\b)[A-Za-z_][A-Za-z0-9_]*\b", "True", expr)
    expr = expr.replace("&&", " and ").replace("||", " or ").replace("!", " not ")
    try:
        return bool(eval(expr, {"__builtins__": {}}, {}))  # noqa: S307 - built only from True/False/and/or/not
    except SyntaxError:
        return True


_AVAILABLE: set[str] | None = None


def available_modules_cached() -> set[str]:
    global _AVAILABLE
    if _AVAILABLE is None:
        _AVAILABLE = available_modules()
    return _AVAILABLE


def live_lines(source: Path) -> list[tuple[int, str]]:
    """(line number, code) for each line Linux compiles in `source`, comments stripped."""
    live = []
    # Each frame: (this branch is live on Linux, an earlier branch of this #if was live).
    frames: list[tuple[bool, bool]] = []
    for number, line in enumerate(source.read_text(encoding="utf-8").splitlines(), 1):
        text = line.split("//", 1)[0].strip()
        if text.startswith("#if"):
            value = _linux_value(text[3:].strip())
            frames.append((value, value))
        elif text.startswith("#elseif"):
            if frames:
                _, taken = frames[-1]
                value = (not taken) and _linux_value(text[len("#elseif") :].strip())
                frames[-1] = (value, taken or value)
        elif text.startswith("#else"):
            if frames:
                _, taken = frames[-1]
                frames[-1] = (not taken, True)
        elif text.startswith("#endif"):
            if frames:
                frames.pop()
        elif text and all(live for live, _ in frames):
            live.append((number, text))
    return live


def unavailable_imports(source: Path, available: set[str]) -> list[str]:
    """Imports Linux compiles in `source` that name a module Linux does not have."""
    found = []
    for number, text in live_lines(source):
        m = IMPORT.match(text)
        if m and m.group(1) not in available:
            found.append(f"{source.relative_to(ROOT)}:{number}: import {m.group(1)}")
    return found


# On Linux these live in FoundationNetworking, which `import Foundation` does not bring in.
NETWORKING_TYPES = re.compile(r"\b(URLRequest|URLSession\w*|HTTPURLResponse|URLResponse|URLProtocol|URLCache)\b")
# Foundation API that swift-corelibs-foundation lacks: Darwin only, so Linux must not compile a use.
DARWIN_ONLY_API = re.compile(
    r"\b(RelativeDateTimeFormatter|ListFormatter|CFNotificationCenter\w*|"
    r"(?:start|stop)AccessingSecurityScopedResource|NSUbiquitous\w*|MarkdownParsingOptions|"
    r"containerURL\(forSecurityApplicationGroupIdentifier)\b"
)


def missing_foundation_api(source: Path) -> list[str]:
    """Live uses of Darwin-only Foundation API, and networking types without `import FoundationNetworking`."""
    lines = live_lines(source)
    found = []
    imports_networking = any(IMPORT.match(t) and IMPORT.match(t).group(1) == "FoundationNetworking" for _, t in lines)
    for number, text in lines:
        if not imports_networking and (m := NETWORKING_TYPES.search(text)):
            found.append(f"{source.relative_to(ROOT)}:{number}: {m.group(1)} needs FoundationNetworking on Linux")
        if m := DARWIN_ONLY_API.search(text):
            found.append(f"{source.relative_to(ROOT)}:{number}: {m.group(1)} is Darwin-only")
    return found


TYPE_DECL = re.compile(r"^(?:public |internal |package |final |open )*(?:struct|enum|class|actor|protocol)\s+([A-Z][A-Za-z0-9_]*)")
# A top-level (unindented) function: a shared test helper such as `waitUntil` lives in its own file.
FUNC_DECL = re.compile(r"^(?:@MainActor |public |internal |package )*func\s+([a-z][A-Za-z0-9_]*)")
ANY_FUNC_DECL = re.compile(r"^\s*(?:@\w+ |public |internal |package |private |fileprivate |static |nonisolated )*func\s+([a-z][A-Za-z0-9_]*)")


def projection_only_types() -> list[str]:
    """Uses, in files Linux compiles, of a type a projected target declares only in a file Linux leaves out.

    `project(...)` keeps a few files of a target; one of them naming a type from a dropped file (LinkController
    on `LiveAPI.Failure`, after #73277 deleted the `LinkServiceFailure` seam) breaks only the Linux compile.
    """
    compiled = compiled_kit_files()
    compiled_set = set(compiled)
    declared_live: set[str] = set()
    for source in compiled:
        for _, t in live_lines(source):
            if m := TYPE_DECL.match(t) or ANY_FUNC_DECL.match(t):
                declared_live.add(m.group(1))
    dropped: set[str] = set()
    for directory in {source.parent for source in compiled}:
        for other in directory.rglob("*.swift"):
            if other not in compiled_set:
                for line in other.read_text(encoding="utf-8").splitlines():
                    if m := TYPE_DECL.match(line) or FUNC_DECL.match(line):
                        dropped.add(m.group(1))
    dropped -= declared_live
    if not dropped:
        return []
    names = "|".join(sorted(dropped))
    # A type is named bare; a function only when called bare (not `x.name(` or `Self.name(`).
    use = re.compile(r"(?<![.\w])(" + names + r")\b(?!:)")
    found = []
    for source in compiled:
        for number, text in live_lines(source):
            if (m := use.search(text)) and not re.search(r'"[^"]*\b' + m.group(1) + r'\b[^"]*"', text):
                found.append(f"{source.relative_to(ROOT)}:{number}: {m.group(1)} is declared only in a file Linux leaves out")
    return found


class MobileKitLinuxProjectionImports(unittest.TestCase):
    def test_reads_the_projection(self) -> None:
        self.assertTrue({"CmuxMobileModel", "CmuxMobileTransport", "CmuxMobileLive"} <= linux_modules())
        files = {p.relative_to(KIT).as_posix() for p in compiled_kit_files()}
        self.assertIn("Sources/CmuxMobileLive/LinkController.swift", files)
        self.assertNotIn("Sources/CmuxMobileModel/Hangs", {str(Path(f).parent) for f in files})

    def test_the_condition_reader(self) -> None:
        global _AVAILABLE
        _AVAILABLE = {"Foundation", "Glibc"}
        try:
            self.assertFalse(_linux_value("canImport(UIKit)"))
            self.assertTrue(_linux_value("canImport(Glibc)"))
            self.assertFalse(_linux_value("os(iOS) || os(macOS)"))
            self.assertTrue(_linux_value("!os(iOS) && DEBUG"))
        finally:
            _AVAILABLE = None

    def test_every_compiled_import_exists_on_linux(self) -> None:
        available = available_modules_cached()
        bad = [hit for source in compiled_kit_files() for hit in unavailable_imports(source, available)]
        self.assertEqual(
            bad, [],
            "guard each with a condition false on Linux (`#if canImport(UIKit)`, `#if os(iOS)`), "
            "or drop the file from the Linux projection in Package.swift",
        )

    def test_no_compiled_file_names_a_type_linux_leaves_out(self) -> None:
        self.assertEqual(
            projection_only_types(), [],
            "add the declaring file to the target's project(...) list, or reach it through a protocol the "
            "projected files declare (LinkServiceFailure), or guard the use",
        )

    def test_every_compiled_foundation_api_exists_on_linux(self) -> None:
        bad = [hit for source in compiled_kit_files() for hit in missing_foundation_api(source)]
        self.assertEqual(
            bad, [],
            "add `#if canImport(FoundationNetworking) import FoundationNetworking #endif`, or put the "
            "Darwin-only call behind `#if canImport(Darwin)` with a Linux branch",
        )


if __name__ == "__main__":
    import sys

    if "--list" in sys.argv:
        avail = available_modules_cached()
        for f in compiled_kit_files():
            for hit in unavailable_imports(f, avail) + missing_foundation_api(f):
                print(hit)
        for hit in projection_only_types():
            print(hit)
        sys.exit(0)
    unittest.main()
