#!/usr/bin/env python3
"""Every repo file an iPhone package plugin reads is in the INTERNAL archive's source.

testflight-build.sh copies only the paths in its `paths=(...)` list into the archive's source
tree, and ios-internal-nightly.yml's ARCHIVE_PATHS decides what its sparse checkout fetches.
A SwiftPM build plugin that reads a file outside both (`repo.appending("scripts/...")`) builds
on a full checkout and fails the archive with "Build input files cannot be found". #43444's
device-glyph generator in Packages/Shared/CmuxDeviceHub did that, and every INTERNAL build
failed from 2026-11-29 06:43Z (run 46235967832).

Patching the two lists (#67207) did not make the builds green: ARCHIVE_PATHS is read from the
builder branch, so a new input reaches the archive only after that branch moves, and the next
plugin to read a repo file would break it again. Leo, 2026-11-29: "clearly, we need to design the
codebase better." So the rule is now at the cause: a package the iPhone app builds reads nothing
outside its own folder, in its Package.swift or its plugins (`.package(path:)` excepted: the walk
follows those, and each package they name is held to the same rule). A plugin's inputs from elsewhere
in the repo are copied into the package, with a test here that each copy matches (the device-glyph
table and its generator in CmuxDeviceHub/GlyphTable/).

This walks the local packages the iPhone app builds (project.yml's packages, then each
Package.swift's `.package(path:)`, transitively), fails on any path that leaves a package, and
still checks both lists cover any plugin input, should one ever be allowed again.
"""
from __future__ import annotations

import os
import re
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/scripts/testflight-build.sh"
WORKFLOW = ROOT / ".github/workflows/ios-internal-nightly.yml"
PROJECT_YML = ROOT / "cmux-next-ios/project.yml"

# Each copy a package keeps of a repo file its plugin reads, and the original it must match.
PACKAGE_COPIES = {
    "Packages/Shared/CmuxDeviceHub/GlyphTable/deviceGlyphKinds.json": "webviews/src/ui/deviceGlyphKinds.json",
    "Packages/Shared/CmuxDeviceHub/GlyphTable/gen-device-glyph-swift.py": "scripts/cmux-next/gen-device-glyph-swift.py",
}

PACKAGE_PATH = re.compile(r'\.package\(\s*path:\s*"([^"]+)"')
REPO_VAR = re.compile(r'let\s+(\w+)\s*=\s*\w+\.appending\((?:path:\s*)?"((?:\.\./)+)"\)')


def script_paths() -> list[str]:
    m = re.search(r"^paths=\((.*?)\)", SCRIPT.read_text(), re.S | re.M)
    assert m, f"paths=(...) not found in {SCRIPT}"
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


# A string literal that climbs out of the folder it is resolved against, or a call that does.
ESCAPE = re.compile(r'"[^"\n]*\.\./[^"\n]*"|\b(?:removingLastComponent|deletingLastPathComponent)\b')


# The manifest's own folder (`URL(fileURLWithPath: #filePath).deletingLastPathComponent()`) stays inside.
PACKAGE_ROOT_IDIOM = re.compile(r'#filePath\)\.deletingLastPathComponent\(\)(?!\.deletingLastPathComponent)')


def escapes(text: str, *, manifest: bool) -> list[tuple[int, str]]:
    """(line, text) for each place a Package.swift or plugin source reaches outside its package."""
    out = []
    for n, line in enumerate(text.splitlines(), 1):
        code = line.split("//", 1)[0]
        if manifest and PACKAGE_PATH.search(code):
            continue
        if ESCAPE.search(PACKAGE_ROOT_IDIOM.sub("", code)):
            out.append((n, line.strip()))
    return out


def package_escapes(pkg: Path) -> list[str]:
    found = []
    sources = [(pkg / "Package.swift", True), *((src, False) for src in sorted((pkg / "Plugins").glob("**/*.swift")))]
    for src, manifest in sources:
        for n, line in escapes(src.read_text(), manifest=manifest):
            found.append(f"{os.path.relpath(src, ROOT)}:{n}: reads outside {os.path.relpath(pkg, ROOT)}: {line}")
    return found


# The Rust the archive compiles (cmux-next-ios/rust and every crate it reaches by path) is staged as
# whole folders (cmux-next-ios, cmux-tui, ...), so a crate may read another staged folder; what it may
# not read is a file outside the staged paths. Test-only files are not compiled by the archive.
RUST_INCLUDE = re.compile(
    r'\binclude(?:_str|_bytes)?!\s*\(\s*"([^"]+)"'
    r'|concat!\s*\(\s*env!\s*\(\s*"CARGO_MANIFEST_DIR"\s*\)\s*,\s*"([^"]+)"'
)
BUILD_RS_PATH = re.compile(r'"((?:\.\./)+[^"]*)"')


def rust_crates() -> list[Path]:
    """The crates the iPhone's Rust FFI build compiles: workspace members and path deps, transitively."""
    def path_deps(table: dict) -> list[str]:
        out = []
        for key in ("dependencies", "build-dependencies", "workspace"):
            sub = table.get(key) or {}
            if key == "workspace":
                sub = sub.get("dependencies") or {}
            out += [v["path"] for v in sub.values() if isinstance(v, dict) and "path" in v]
        for target in (table.get("target") or {}).values():
            out += path_deps(target)
        return out

    ws = ROOT / "cmux-next-ios/rust"
    manifest = tomllib.loads((ws / "Cargo.toml").read_text())
    todo = [ws / m for m in manifest["workspace"]["members"]] + [ws / p for p in path_deps(manifest)]
    seen: set[Path] = set()
    while todo:
        crate = Path(os.path.normpath(todo.pop()))
        if crate in seen or not (crate / "Cargo.toml").is_file():
            continue
        seen.add(crate)
        todo += [crate / p for p in path_deps(tomllib.loads((crate / "Cargo.toml").read_text()))]
    return sorted(seen)


def test_only(crate: Path, src: Path) -> bool:
    parts = src.relative_to(crate).parts
    return bool({"tests", "benches", "examples", "target"} & set(parts[:-1])) or src.name == "tests.rs" or src.name.endswith("_tests.rs")


def rust_reads(crate: Path) -> list[tuple[Path, str]]:
    """(file, repo-relative path) for each file a compiled crate source or build.rs reads by literal path."""
    found = []
    for src in sorted(crate.rglob("*.rs")):
        if test_only(crate, src):
            continue
        text = "\n".join(line.split("//", 1)[0] for line in src.read_text(errors="replace").splitlines())
        for rel, manifest_rel in RUST_INCLUDE.findall(text):
            target = (src.parent / rel) if rel else (crate / manifest_rel.lstrip("/"))
            found.append((src, os.path.relpath(os.path.normpath(target), ROOT)))
        if src.name == "build.rs" and src.parent == crate:
            for rel in BUILD_RS_PATH.findall(text):
                found.append((src, os.path.relpath(os.path.normpath(crate / rel), ROOT)))
    return found


# #43444's plugin, as it shipped: the detector must catch it.
PLUGIN_43444 = """
        let root = context.package.directory
        let repo = root.appending("../../../")
        let script = repo.appending("scripts/cmux-next/gen-device-glyph-swift.py")
"""


class ArchiveInputsTests(unittest.TestCase):
    def test_walk_reaches_the_device_hub(self) -> None:
        # The walk finds the package that broke the builder, so an empty walk can't pass.
        self.assertIn(ROOT / "Packages/Shared/CmuxDeviceHub", ios_packages())

    def test_no_ios_package_reads_outside_itself(self) -> None:
        found = [line for pkg in ios_packages() for line in package_escapes(pkg)]
        self.assertEqual(found, [], "\n" + "\n".join(found) + "\nCheck the input in under the package"
                         " (a copy with a match test, as PACKAGE_COPIES) instead.")

    def test_detector_catches_the_43444_plugin(self) -> None:
        self.assertEqual([n for n, _ in escapes(PLUGIN_43444, manifest=False)], [3])
        self.assertEqual(escapes('.package(path: "../CmuxEgress"),', manifest=True), [])
        self.assertEqual(len(escapes('.binaryTarget(name: "X", path: "../../x.xcframework"),', manifest=True)), 1)
        self.assertEqual(escapes('// see ../../scripts', manifest=True), [])
        self.assertEqual(escapes('let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()', manifest=True), [])
        self.assertEqual(len(escapes('URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()', manifest=True)), 1)

    def test_rust_reads_only_staged_files(self) -> None:
        crates = rust_crates()
        self.assertIn(ROOT / "cmux-tui/crates/cmux-braid-path", crates)  # the walk reaches cmux-tui
        script = script_paths()
        bad = [f"{os.path.relpath(src, ROOT)}: reads {rel}, which testflight-build.sh's paths=(...) does not stage"
               for crate in crates for src, rel in rust_reads(crate) if not in_script(rel, script)]
        self.assertEqual(bad, [], "\n" + "\n".join(bad))

    def test_rust_detector(self) -> None:
        self.assertEqual(RUST_INCLUDE.findall('include_str!("../../../../webviews/x.json")'), [("../../../../webviews/x.json", "")])
        self.assertEqual(RUST_INCLUDE.findall('concat!(env!("CARGO_MANIFEST_DIR"), "/../../webviews/x")'), [("", "/../../webviews/x")])
        self.assertFalse(in_script("webviews/src/ui/x.json", script_paths()))
        self.assertTrue(test_only(ROOT / "c", ROOT / "c/tests/outage.rs"))
        self.assertFalse(test_only(ROOT / "c", ROOT / "c/src/lib.rs"))

    def test_package_copies_match(self) -> None:
        stale = [f"{copy} differs from {orig}: cp {orig} {copy}" for copy, orig in PACKAGE_COPIES.items()
                 if (ROOT / copy).read_bytes() != (ROOT / orig).read_bytes()]
        self.assertEqual(stale, [], "\n" + "\n".join(stale))

    def test_device_hub_plugin_reads_its_copies(self) -> None:
        plugin = (ROOT / "Packages/Shared/CmuxDeviceHub/Plugins/DeviceGlyphGeneratorPlugin/Plugin.swift").read_text()
        for copy in PACKAGE_COPIES:
            self.assertIn(Path(copy).name, plugin)

    def test_every_plugin_input_is_archived(self) -> None:
        script, archive = script_paths(), archive_paths()
        missing = []
        for pkg in ios_packages():
            for src, rel in plugin_inputs(pkg):
                where = os.path.relpath(src, ROOT)
                if not (ROOT / rel).exists():
                    missing.append(f"{where}: reads {rel}, which is not in the repo")
                    continue
                if not in_script(rel, script):
                    missing.append(f"{where}: reads {rel}; add it to paths=(...) in {SCRIPT.relative_to(ROOT)}")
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
