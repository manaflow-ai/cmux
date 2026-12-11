#!/usr/bin/env python3
"""Every web bundle builder makes the generated webviews sources its bundle imports.

webviews/src/githubRefs.wasm.ts is gitignored build output (scripts/ci/generated-files.json "github-refs-wasm",
webviews/scripts/gen-github-refs-wasm.mjs). cmux#79065 (5998f7ad4b86, 2026-12-09) imported it from
githubRefsStore.ts and made it only in webviews' postinstall and scripts/cmux-next/build-web-bundles.sh. The dev
build's workers run each builder alone on a tree whose node_modules is already there, so no postinstall ran, and
every dev build of feat-cmux-next failed in the agent pane and pages bundles with
`Could not resolve "./githubRefs.wasm"` (dev build bld_bc1289e3cdb44a00, 2026-12-11), far from the change.

This fails on the pull request instead. For each "build" generator under webviews/scripts/ whose output a
webviews/src module imports, each builder build-web-bundles.sh starts (`spawn NAME SCRIPT`) must run it:
- directly (a line of the builder that is not a comment names the generator's script), or
- through gen-strings.mjs, which the builders run and which runs the feature tips, design scale and protocol
  generators (it names them in its code).
Whether a builder's bundle imports an output is read by walking the relative imports from its entries (ENTRIES).

Run: python3 -I tests/test_web_build_generators.py
"""
from __future__ import annotations

import fnmatch
import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
WEBVIEWS = ROOT / "webviews"
SRC = WEBVIEWS / "src"
MANIFEST = ROOT / "scripts/ci/generated-files.json"
BUNDLES = ROOT / "scripts/cmux-next/build-web-bundles.sh"
GEN_STRINGS = "scripts/pages/gen-strings.mjs"



def vite_app_entries() -> list[str]:
    """webviews/vite.config.ts's rolldown inputs, an HTML input read for its module script."""
    block = re.search(r"\binput:\s*\{(.*?)\}", (WEBVIEWS / "vite.config.ts").read_text(), re.S)
    entries = []
    for rel in re.findall(r':\s*"([^"]+)"', block.group(1) if block else ""):
        if rel.endswith(".html"):
            html = (WEBVIEWS / rel).read_text()
            entries += [m.lstrip("./").lstrip("/") for m in re.findall(r'<script[^>]*type="module"[^>]*src="([^"]+)"', html)]
        else:
            entries.append(rel)
    return entries


# Each builder build-web-bundles.sh starts, and the webviews entries it bundles.
ENTRIES = {
    "agent-pane": lambda: ["src/agent-session/acpmux/main.tsx"],
    "pages": lambda: sorted(p.relative_to(WEBVIEWS).as_posix() for p in SRC.glob("pages/*/main.tsx")),
    "agent-activity": lambda: ["src/agent-activity/main.tsx"],
    "optchat-inspector": lambda: ["src/optchat-inspector/main.tsx"],
    "webviews-app": vite_app_entries,
}

SPAWN = re.compile(r'^\s*spawn\s+([\w-]+)\s+(?:env\s+(?:\S+=\S+\s+\\?\s*)*)?"\$ROOT/([^"]+)"', re.M)
IMPORT = re.compile(r'(?:\bfrom\s*|\bimport\s*\(?\s*)["\'](\.{1,2}/[^"\']+)["\']')
EXTENSIONS = ("", ".ts", ".tsx", ".mts", ".js", ".mjs", "/index.ts", "/index.tsx")
TEST_FILE = re.compile(r"\.(test|spec|gallery)\.[cm]?[jt]sx?$")


def code_lines(text: str) -> str:
    """The lines of a shell or JavaScript file that are not comments."""
    return "\n".join(line for line in text.splitlines() if not re.match(r"\s*(#|//|\*)", line))


def resolve(importer: Path, spec: str) -> Path | None:
    base = (importer.parent / spec).resolve()
    for ext in EXTENSIONS:
        candidate = Path(f"{base}{ext}")
        if candidate.is_file():
            return candidate
    return None


def imports(path: Path) -> list[Path]:
    try:
        text = path.read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        return []
    found = []
    for spec in IMPORT.findall(text):
        target = resolve(path, spec)
        if target is not None:
            found.append(target)
    return found


def missing_import(importer: Path, spec: str) -> Path | None:
    """The file SPEC names when it is a gitignored output not on disk (a clean checkout): its .ts path."""
    base = (importer.parent / spec).resolve()
    return None if resolve(importer, spec) else Path(f"{base}.ts")


def generators() -> list[dict]:
    """The "build" generators under webviews/scripts/ with an output file under webviews/src/ that a module imports."""
    manifest = json.loads(MANIFEST.read_text())
    sources = [p for p in SRC.rglob("*") if p.suffix in {".ts", ".tsx", ".mts", ".js", ".mjs"}
               and not TEST_FILE.search(p.name) and "node_modules" not in p.parts]
    imported: dict[Path, Path] = {}
    for source in sources:
        text = source.read_text(encoding="utf-8", errors="replace")
        for spec in IMPORT.findall(text):
            target = resolve(source, spec) or missing_import(source, spec)
            imported.setdefault(target.resolve(), source)
    out = []
    for entry in manifest["generators"]:
        if entry.get("status") != "build" or not entry["generator"].startswith("webviews/scripts/"):
            continue
        hits = []
        for pattern in entry["outputs"]:
            if not pattern.startswith("webviews/src/"):
                continue
            for target, importer in imported.items():
                rel = target.relative_to(ROOT).as_posix() if target.is_relative_to(ROOT) else ""
                if rel and fnmatch.fnmatch(rel, pattern):
                    hits.append((rel, importer.relative_to(ROOT).as_posix()))
        if hits:
            out.append({**entry, "imported": sorted(hits)})
    return out


def builders() -> dict[str, str]:
    return {name: script for name, script in SPAWN.findall(BUNDLES.read_text())}


def reaches(entries: list[str], outputs: set[str]) -> str | None:
    """The first output (repo-relative) the entries' relative imports reach, or None."""
    seen: set[Path] = set()
    todo = [(WEBVIEWS / e).resolve() for e in entries]
    while todo:
        path = todo.pop()
        if path in seen:
            continue
        seen.add(path)
        text = path.read_text(encoding="utf-8", errors="replace") if path.is_file() else ""
        for spec in IMPORT.findall(text):
            target = resolve(path, spec) or missing_import(path, spec)
            rel = target.relative_to(ROOT).as_posix() if target.is_relative_to(ROOT) else ""
            if rel in outputs:
                return rel
            if target.is_file():
                todo.append(target)
    return None


class WebBuildGenerators(unittest.TestCase):
    def test_every_builder_has_its_entries(self) -> None:
        self.assertEqual(sorted(builders()), sorted(ENTRIES),
                         "build-web-bundles.sh's builders changed: list each one's entries in ENTRIES")
        for name, entries in ENTRIES.items():
            self.assertTrue(entries(), name)
            for entry in entries():
                self.assertTrue((WEBVIEWS / entry).is_file(), f"{name}: webviews/{entry} does not exist")

    def test_the_wasm_store_is_seen_as_a_bundle_input(self) -> None:
        gen = {g["id"]: g for g in generators()}["github-refs-wasm"]
        self.assertEqual(reaches(ENTRIES["agent-pane"](), {rel for rel, _ in gen["imported"]}),
                         "webviews/src/githubRefs.wasm.ts")

    def test_every_builder_makes_the_generated_sources_it_bundles(self) -> None:
        gen_strings = code_lines((WEBVIEWS / GEN_STRINGS).read_text())
        problems = []
        for gen in generators():
            script = gen["generator"].removeprefix("webviews/")
            via_strings = script != GEN_STRINGS and Path(script).stem in gen_strings
            outputs = {rel for rel, _ in gen["imported"]}
            for builder, path in builders().items():
                hit = reaches(ENTRIES[builder](), outputs) if builder in ENTRIES else None
                if not hit:
                    continue
                code = code_lines((ROOT / path).read_text())
                if script in code or (via_strings and GEN_STRINGS in code):
                    continue
                problems.append(f"{builder} ({path}) bundles {hit} (gitignored build output) but never runs "
                                f"webviews/{script}: a builder run alone, as the dev build runs it, cannot resolve it")
        self.assertEqual(problems, [], "\n".join(problems))


if __name__ == "__main__":
    unittest.main()
