#!/usr/bin/env python3
"""Every cmux test that reads a script this repository owns runs in cmux-guards (guards.txt), or is known unguarded.

Why: on 2026-12-10 feat-cmux-next carried 16 reds in tests/test_cmux_next_fast_gates.py, tests/test_ci_change_areas.py
and tests/test_cargo_locks_explain.py, several from changes to scripts/ci that landed here green: #3845 made
cmux_next_fast_gates.py import pr_head_ref, #3949 routed Packages/Shared, d3adb028 routed webviews, #4201 sent
apt-ensure.sh through timeout.sh. Those tests are cmux's, they read these scripts, and guards.txt did not list them,
so the guard run that judges a change here never ran them; cmux then took the change with the next pin bump and
the tests went red on its base, where a file already red hides each later break in it.

The run reads the disposable checkout's actual guards.txt and owner path inventory, both written by run_guards.py\noverlay from the selected owner source. The retired product manifest and the published fixture inventory are\nnot evidence of owner execution.
KNOWN_UNGUARDED (tests/fixtures/unguarded_script_readers.txt) is shrink-only: a new cmux test that reads an owned
script must be listed in guards.txt; one that becomes guarded or stops reading them leaves the list.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KNOWN = Path(__file__).resolve().parent / "fixtures" / "unguarded_script_readers.txt"
OWNER_PATHS = ".cmux-guard-owned-paths.json"


def lines(path: Path) -> list[str]:
    return [l.strip() for l in path.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")]


def owned(root: Path) -> set[str]:
    paths = json.loads((root / OWNER_PATHS).read_text(encoding="utf-8"))
    if not isinstance(paths, list) or not all(isinstance(p, str) for p in paths):
        raise ValueError("invalid owner guard path inventory")
    return set(paths)


def unguarded_readers(root: Path) -> set[str]:
    own = owned(root)
    listed = set(lines(root / "guards.txt"))
    scripts = sorted((p for p in own if p.startswith("scripts/ci/") and not p.startswith("scripts/ci/_vendor/")
                      and "/test_" not in p and "/tests/" not in p), key=len, reverse=True)
    if not scripts:
        raise ValueError("owner guard inventory contains no CI scripts")
    reads = re.compile("|".join(re.escape(s) for s in scripts))
    found = set()
    for test in (root / "tests").glob("test_*.py"):
        rel = f"tests/{test.name}"
        if rel in own or rel in listed:
            continue
        if reads.search(test.read_text(encoding="utf-8", errors="replace")):
            found.add(rel)
    return found


class ScriptReadersAreGuards(unittest.TestCase):
    def test_a_cmux_test_that_reads_an_owned_script_is_a_guard(self):
        inventory = ROOT / OWNER_PATHS
        self.assertTrue(inventory.is_file(), f"{ROOT} lacks the owner inventory: run this through run_guards.py --cmux")
        found = unguarded_readers(ROOT)
        known = set(lines(KNOWN))
        self.assertEqual(sorted(found - known), [],
                         "cmux tests that read a script this repository owns: list each in guards.txt, so a change "
                         "here runs it before cmux takes the change")
        self.assertEqual(sorted(known - found), [],
                         "now guarded, deleted or no longer reading an owned script: drop from "
                         "tests/fixtures/unguarded_script_readers.txt")

    def test_the_detector_finds_a_reader(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests" / "fixtures").mkdir(parents=True)
            (root / OWNER_PATHS).write_text(json.dumps(["scripts/ci/a_route.py", "tests/test_owned.py"]))
            (root / "guards.txt").write_text("tests/test_listed.py\n")
            (root / "tests" / "fixtures" / "ci_infra_guards.txt").write_text("tests/test_published_only.py\n")
            for name in ("test_listed", "test_owned", "test_reader", "test_published_only"):
                (root / "tests" / f"{name}.py").write_text("scripts/ci/a_route.py\n")
            (root / "tests" / "test_other.py").write_text("scripts/ci/product_only.py\n")
            self.assertEqual(unguarded_readers(root), {"tests/test_reader.py", "tests/test_published_only.py"})

    def test_missing_empty_and_malformed_inventory_fail(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "guards.txt").write_text("")
            with self.assertRaises(FileNotFoundError):
                owned(root)
            (root / OWNER_PATHS).write_text("[]")
            with self.assertRaisesRegex(ValueError, "no CI scripts"):
                unguarded_readers(root)
            (root / OWNER_PATHS).write_text('{"wrong": "scripts/ci/a_route.py"}')
            with self.assertRaisesRegex(ValueError, "invalid owner"):
                owned(root)


if __name__ == "__main__":
    unittest.main()
