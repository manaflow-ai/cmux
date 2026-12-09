#!/usr/bin/env python3
"""Every package in CmuxMobileKit's Linux projection imports `os` only behind an Apple guard.

swift-linux-packages.yml (group ios-kit) builds cmux-next-ios/CmuxMobileKit with CMUX_SWIFTPM_TARGET_LINUX=1, which
swaps the manifest's dependencies for a short list of path packages. Linux has no `os` module, so one bare `import os`
in any of them (or in a package they reach by path) fails the whole suite: "no such module 'os'". CmuxTelemetryUplink
joined the projection in #74957 and CmuxSurfaceLatency in #77876, each with a bare `import os` for
OSAllocatedUnfairLock; the job stayed red and its Mac fallback could not run. The fix is the guard
`#if canImport(os)` plus the package's portable lock (OSAllocatedUnfairLock+Portable.swift), as CmuxEgress does.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "cmux-next-ios" / "CmuxMobileKit"
# A condition that is false on Linux: the import inside it never reaches the Linux compiler.
APPLE_ONLY = re.compile(
    r"canImport\((os|Darwin|UIKit|AppKit|SwiftUI|Network|ObjectiveC|CoreGraphics|Combine)\)"
    r"|os\((macOS|iOS|tvOS|watchOS|visionOS)\)"
)
PATH_DEP = re.compile(r'\.package\(path:\s*"([^"]+)"')


def linux_projection_packages() -> list[Path]:
    manifest = (KIT / "Package.swift").read_text(encoding="utf-8")
    block = manifest[manifest.index('environment["CMUX_SWIFTPM_TARGET_LINUX"] == "1"'):]
    block = block[block.index("package.dependencies = ["):]
    block = block[: block.index("\n    ]")]
    todo = [(KIT / p).resolve() for p in PATH_DEP.findall(block)]
    seen: set[Path] = set()
    while todo:
        pkg = todo.pop()
        if pkg in seen or not (pkg / "Package.swift").exists():
            continue
        seen.add(pkg)
        todo += [(pkg / p).resolve() for p in PATH_DEP.findall((pkg / "Package.swift").read_text(encoding="utf-8"))]
    return sorted(seen)


def bare_os_imports(pkg: Path) -> list[str]:
    found = []
    for source in sorted(pkg.glob("Sources/**/*.swift")):
        guards: list[bool] = []
        for number, line in enumerate(source.read_text(encoding="utf-8").splitlines(), 1):
            text = line.strip()
            if text.startswith("#if"):
                guards.append(bool(APPLE_ONLY.search(text)))
            elif text.startswith(("#elseif", "#else")):
                if guards:
                    guards[-1] = False
            elif text.startswith("#endif"):
                if guards:
                    guards.pop()
            elif re.fullmatch(r"(@_exported\s+)?import\s+os", text) and not any(guards):
                found.append(f"{source.relative_to(ROOT)}:{number}")
    return found


class MobileKitLinuxOsImport(unittest.TestCase):
    def test_projection_reaches_the_telemetry_packages(self) -> None:
        names = {p.name for p in linux_projection_packages()}
        self.assertTrue({"CmuxTelemetryUplink", "CmuxSurfaceLatency", "CmuxEgress"} <= names, names)

    def test_no_bare_import_os(self) -> None:
        bare = [hit for pkg in linux_projection_packages() for hit in bare_os_imports(pkg)]
        self.assertEqual(bare, [], "guard with `#if canImport(os)` and add OSAllocatedUnfairLock+Portable.swift")


if __name__ == "__main__":
    unittest.main()
