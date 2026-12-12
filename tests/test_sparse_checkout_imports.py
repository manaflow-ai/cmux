"""Every workflow sparse checkout carries the scripts/ci modules its listed scripts import at module level.

A sparse checkout lists the scripts a job runs; a module one of them imports at load time that the list leaves out is a
ModuleNotFoundError on the runner only. scripts/ci/ci_steps.py started importing fleet_config (cmux-infra main), and the
pr router's "Post the iOS fast verdict status" step then failed on every head, so cmux/ios-fast never posted and the land
queue stopped (cmux#78543, run 48426359011). Imports inside a function are left out: they load only on that path.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
TOP_IMPORT = re.compile(r"^(?:import|from)\s+([A-Za-z_]\w*)", re.M)
SPARSE = re.compile(r"^(\s*)sparse-checkout:\s*\|\s*$")


def module_closure(path: str, modules: set[str], seen: set[str]) -> None:
    if path in seen or not (ROOT / path).is_file():
        return
    seen.add(path)
    for name in TOP_IMPORT.findall((ROOT / path).read_text(errors="ignore")):
        if name in modules:
            module_closure(f"scripts/ci/{name}.py", modules, seen)


def sparse_lists(text: str):
    lines = text.splitlines()
    for at, line in enumerate(lines):
        if not SPARSE.match(line):
            continue
        listed, indent = [], None
        for entry in lines[at + 1:]:
            if not entry.strip():
                break
            width = len(entry) - len(entry.lstrip())
            indent = width if indent is None else indent
            if width < indent:
                break
            listed.append(entry.strip())
        yield at + 1, listed


class SparseCheckoutImportsTests(unittest.TestCase):
    def test_every_sparse_checkout_carries_its_scripts_module_imports(self) -> None:
        modules = {p.stem for p in CI.glob("*.py")}
        missing = []
        for workflow in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
            for line, listed in sparse_lists(workflow.read_text()):
                def covered(path: str) -> bool:
                    return any(path == x or (x.endswith("/") and path.startswith(x)) for x in listed)
                needed: set[str] = set()
                for entry in listed:
                    if entry.startswith("scripts/ci/") and entry.endswith(".py"):
                        module_closure(entry, modules, needed)
                gaps = sorted(p for p in needed if not covered(p))
                if gaps:
                    missing.append(f"{workflow.name}:{line}: {', '.join(gaps)}")
        self.assertEqual(missing, [], "sparse checkouts that leave out a module their scripts import at load time")


if __name__ == "__main__":
    unittest.main()
