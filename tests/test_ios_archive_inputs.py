#!/usr/bin/env python3
"""Every repo file an iPhone package plugin reads is in the Demo and INTERNAL sources.

testflight-build.sh copies only the paths in its `paths=(...)` list into the archive's source
tree, and ios-internal-nightly.yml's ARCHIVE_PATHS decides what its sparse checkout fetches.
A SwiftPM build plugin that reads a file outside both (`repo.appending("scripts/...")`) builds
on a full checkout and fails the archive with "Build input files cannot be found". #43444's
device-glyph generator in Packages/Shared/CmuxDeviceHub did that, and every INTERNAL build
failed from 2026-11-29 06:43Z (run 46235967832).

This walks the local packages the iPhone app builds (project.yml's packages, then each
Package.swift's `.package(path:)`, transitively), reads every plugin source's repo inputs, and
checks the source lists for both builds and the INTERNAL sparse checkout.
"""
from __future__ import annotations

import os
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/testflight-build.sh"
DEMO_SCRIPT = ROOT / "cmux-next-ios/scripts/demo-build.sh"
WORKFLOW = ROOT / ".github/workflows/ios-internal-nightly.yml"
PROJECT_YML = ROOT / "cmux-next-ios/project.yml"

PACKAGE_PATH = re.compile(r'\.package\(\s*path:\s*"([^"]+)"')
REPO_VAR = re.compile(r'let\s+(\w+)\s*=\s*\w+\.appending\((?:path:\s*)?"((?:\.\./)+)"\)')


def script_paths(script: Path = SCRIPT) -> list[str]:
    m = re.search(r"^paths=\((.*?)\)", script.read_text(), re.S | re.M)
    assert m, f"paths=(...) not found in {script}"
    body = "\n".join(line.split("#", 1)[0] for line in m.group(1).splitlines())
    return body.split()


def archive_paths() -> list[str]:
    lines = WORKFLOW.read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "ARCHIVE_PATHS: |")
    indent = len(lines[start]) - len(lines[start].lstrip())
    out = []
    for line in lines[start + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        if line.strip():
            out.append(line.strip())
    assert out, f"ARCHIVE_PATHS is empty in {WORKFLOW}"
    return out


def in_script(rel: str, paths: list[str]) -> bool:
    return any(rel == p or rel.startswith(p.rstrip("/") + "/") for p in paths)


def in_archive(rel: str, patterns: list[str]) -> bool:
    # Only the plain patterns: `/dir/` is everything under dir, `/file` is that file.
    for p in patterns:
        if p.startswith("!") or "*" in p:
            continue
        p = p.lstrip("/")
        if rel == p or (p.endswith("/") and rel.startswith(p)):
            return True
    return False


def ios_packages() -> list[Path]:
    seeds = [PROJECT_YML.parent / m for m in re.findall(r"^\s+path:\s*(\S+)\s*$", PROJECT_YML.read_text(), re.M)]
    seen: set[Path] = set()
    todo = [Path(os.path.normpath(s)) for s in seeds if (s / "Package.swift").is_file()]
    while todo:
        pkg = todo.pop()
        if pkg in seen:
            continue
        seen.add(pkg)
        for rel in PACKAGE_PATH.findall((pkg / "Package.swift").read_text()):
            dep = Path(os.path.normpath(pkg / rel))
            if (dep / "Package.swift").is_file():
                todo.append(dep)
    return sorted(seen)


def plugin_inputs(pkg: Path) -> list[tuple[Path, str]]:
    """(plugin source, repo-relative path) for every `<repo>.appending("...")` in the package's plugins."""
    found = []
    for src in sorted((pkg / "Plugins").glob("**/*.swift")):
        text = src.read_text()
        for var, up in REPO_VAR.findall(text):
            base = Path(os.path.normpath(pkg / up))
            for rel in re.findall(rf'\b{var}\.appending\((?:path:\s*)?"([^"]+)"\)', text):
                found.append((src, os.path.relpath(os.path.normpath(base / rel), ROOT)))
    return found


class ArchiveInputsTests(unittest.TestCase):
    def test_walk_reaches_the_device_hub_plugin(self) -> None:
        # The extractor finds the plugin that broke the builder, so an empty walk can't pass.
        inputs = {rel for pkg in ios_packages() for _, rel in plugin_inputs(pkg)}
        self.assertIn("webviews/src/ui/deviceGlyphKinds.json", inputs)
        self.assertIn("scripts/cmux-next/gen-device-glyph-swift.py", inputs)

    def test_every_plugin_input_is_archived(self) -> None:
        script, demo, archive = script_paths(), script_paths(DEMO_SCRIPT), archive_paths()
        missing = []
        for pkg in ios_packages():
            for src, rel in plugin_inputs(pkg):
                where = os.path.relpath(src, ROOT)
                if not (ROOT / rel).exists():
                    missing.append(f"{where}: reads {rel}, which is not in the repo")
                    continue
                if not in_script(rel, script):
                    missing.append(f"{where}: reads {rel}; add it to paths=(...) in {SCRIPT.relative_to(ROOT)}")
                if not in_script(rel, demo):
                    missing.append(f"{where}: reads {rel}; add it to paths=(...) in {DEMO_SCRIPT.relative_to(ROOT)}")
                if not in_archive(rel, archive):
                    missing.append(f"{where}: reads {rel}; add /{rel} to ARCHIVE_PATHS in {WORKFLOW.relative_to(ROOT)}")
        self.assertEqual(missing, [], "\n" + "\n".join(missing))

    def test_matchers(self) -> None:
        self.assertTrue(in_script("Packages/Shared/X/a.swift", ["Packages"]))
        self.assertFalse(in_script("PackagesX/a", ["Packages"]))
        self.assertTrue(in_archive("mux/a", ["/mux/"]))
        self.assertTrue(in_archive("a/b.json", ["/a/b.json"]))
        self.assertFalse(in_archive("a/b.json", ["!/a/", "/a/b.jsonx"]))


if __name__ == "__main__":
    unittest.main()
