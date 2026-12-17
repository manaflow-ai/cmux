#!/usr/bin/env python3
"""Every web bundle builder makes the generated webviews sources its bundle imports.

cmux#79065 (5998f7ad4b86) imported webviews/src/githubRefs.wasm.ts, gitignored build output, and made it only in
postinstall and build-web-bundles.sh. The dev build runs each builder alone with node_modules already there, so every
dev build failed with `Could not resolve "./githubRefs.wasm"` (bld_bc1289e3cdb44a00, 2026-12-11).

Rule: a builder build-web-bundles.sh starts whose entries import an output of a "build" generator under
webviews/scripts/ (scripts/ci/generated-files.json) runs that generator, directly or through gen-strings.mjs.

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
GEN_STRINGS = "scripts/pages/gen-strings.mjs"
# Bundle builders write an output tree with ``--out``.  The script also starts
# an in-tree inspector freshness check in parallel with ``--check``.  That
# check is not a bundle builder and has no web entry to inspect.
SPAWN = re.compile(r'^\s*spawn\s+([\w-]+)\s+"\$ROOT/([^"]+)"(?=[^\n]*--out)', re.M)
IMPORT = re.compile(r'(?:\bfrom\s*|\bimport\s*\(?\s*)["\'](\.{1,2}/[^"\']+)["\']')
EXTENSIONS = ("", ".ts", ".tsx", ".mts", ".js", ".mjs", "/index.ts", "/index.tsx")


def vite_app_entries() -> list[str]:
    """webviews/vite.config.ts's inputs; an HTML input gives its module scripts."""
    block = re.search(r"\binput:\s*\{(.*?)\}", (WEBVIEWS / "vite.config.ts").read_text(), re.S)
    entries = []
    for rel in re.findall(r':\s*"([^"]+)"', block.group(1) if block else ""):
        if rel.endswith(".html"):
            html = (WEBVIEWS / rel).read_text()
            entries += [m.lstrip("./") for m in re.findall(r'<script[^>]*type="module"[^>]*src="([^"]+)"', html)]
        else:
            entries.append(rel)
    return entries


# The webviews entries of each builder build-web-bundles.sh starts.
ENTRIES = {
    "agent-pane": lambda: ["src/agent-session/acpmux/main.tsx"],
    "pages": lambda: sorted(p.relative_to(WEBVIEWS).as_posix() for p in WEBVIEWS.glob("src/pages/*/main.tsx")),
    "agent-activity": lambda: ["src/agent-activity/main.tsx"],
    "optchat-inspector": lambda: ["src/optchat-inspector/main.tsx"],
    "webviews-app": vite_app_entries,
}


def code(path: Path) -> str:
    """The lines of a shell or JavaScript file that are not comments."""
    return "\n".join(l for l in path.read_text().splitlines() if not re.match(r"\s*(#|//|\*)", l))


def target(importer: Path, spec: str) -> str:
    """The repo path SPEC names; a missing file (gitignored output, clean checkout) as its .ts path."""
    base = (importer.parent / spec).resolve()
    found = next((Path(f"{base}{e}") for e in EXTENSIONS if Path(f"{base}{e}").is_file()), Path(f"{base}.ts"))
    return found.relative_to(ROOT).as_posix() if found.is_relative_to(ROOT) else ""


def reached(entries: list[str]) -> set[str]:
    """Every repo path the entries' relative imports reach."""
    seen: set[str] = set()
    todo = [(WEBVIEWS / e).relative_to(ROOT).as_posix() for e in entries]
    while todo:
        rel = todo.pop()
        if rel in seen:
            continue
        seen.add(rel)
        path = ROOT / rel
        if path.is_file() and path.suffix in {".ts", ".tsx", ".mts", ".js", ".mjs"}:
            todo += [target(path, spec) for spec in IMPORT.findall(path.read_text(errors="replace"))]
    return seen


def builders() -> dict[str, str]:
    return dict(SPAWN.findall((ROOT / "scripts/cmux-next/build-web-bundles.sh").read_text()))


def build_generators() -> list[dict]:
    manifest = json.loads((ROOT / "scripts/ci/generated-files.json").read_text())
    return [g for g in manifest["generators"] if g.get("status") == "build" and g["generator"].startswith("webviews/scripts/")]


class WebBuildGenerators(unittest.TestCase):
    def test_every_builder_has_its_entries(self) -> None:
        self.assertEqual(sorted(builders()), sorted(ENTRIES), "build-web-bundles.sh's builders changed: list each in ENTRIES")
        for name, entries in ENTRIES.items():
            self.assertTrue(entries(), name)
            for entry in entries():
                self.assertTrue((WEBVIEWS / entry).is_file(), f"{name}: webviews/{entry} does not exist")

    def test_the_agent_pane_reaches_the_wasm_store(self) -> None:
        self.assertIn("webviews/src/githubRefs.wasm.ts", reached(ENTRIES["agent-pane"]()))

    def test_every_builder_makes_the_generated_sources_it_bundles(self) -> None:
        gen_strings = code(WEBVIEWS / GEN_STRINGS)
        problems = []
        for builder, script_path in builders().items():
            paths = reached(ENTRIES[builder]())
            text = code(ROOT / script_path)
            for gen in build_generators():
                script = gen["generator"].removeprefix("webviews/")
                hit = next((p for p in sorted(paths) for o in gen["outputs"] if fnmatch.fnmatch(p, o)), None)
                via_strings = script != GEN_STRINGS and Path(script).stem in gen_strings and GEN_STRINGS in text
                if hit and script not in text and not via_strings:
                    problems.append(f"{builder} ({script_path}) bundles {hit} (gitignored build output) but never runs "
                                    f"webviews/{script}: a builder run alone, as the dev build runs it, cannot resolve it")
        self.assertEqual(problems, [], "\n".join(problems))


if __name__ == "__main__":
    unittest.main()
