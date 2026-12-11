#!/usr/bin/env python3
"""step_key reads a step's inputs through its `ignore` globs, as routed() does (CI v2 step 11).

Found by replaying 216 merged cmux PR heads: ios-kit's key moved for a SECURITY.md edit its route skips."""
from __future__ import annotations

import sys
import textwrap
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402


def table() -> ci_steps.Table:
    steps = textwrap.dedent('''
        [step.s]
        job = "linux"
        inputs = ["pkg/**"]
        ignore = ["pkg/*.md", "!pkg/keep.md"]
        run = "true"
    ''')
    return ci_steps.parse(tomllib.loads(f'[jobs]\nlinux = "l"\nadvisory = "a"\n{steps}'))


class StepGlobCacheTest(unittest.TestCase):
    def test_compilation_is_reused_without_changing_matching(self) -> None:
        pattern = ci_steps.glob_pattern
        pattern.cache_clear()
        self.addCleanup(pattern.cache_clear)
        globs = ["pkg/**", "**/*.rs", "pkg/*.md", "pkg/?", "pkg/**/a.py", "literal.[x]"]
        paths = ["pkg/NOTE.md", "pkg/keep.md", "pkg/deep/a.py", "pkg/a.py", "a.rs", "pkg/x", "literal.[x]"]
        expected = [[bool(pattern.__wrapped__(g).match(p)) for p in paths] for g in globs]
        for _ in range(5):
            self.assertEqual([[bool(pattern(g).match(p)) for p in paths] for g in globs], expected)
        info = pattern.cache_info()
        self.assertEqual(info.misses, len(globs))
        self.assertEqual(info.hits, 5 * len(globs) * len(paths) - len(globs))
        self.assertEqual(info.maxsize, 4096)
        self.assertIs(pattern("pkg/**"), pattern("pkg/**"))


class StepKeyIgnoreTest(unittest.TestCase):
    def test_a_path_the_step_ignores_leaves_its_key_alone(self) -> None:
        t = table()
        step = t.steps["s"]
        old = [("pkg/a.swift", "100644", "1"), ("pkg/NOTE.md", "100644", "1"), ("pkg/keep.md", "100644", "1")]
        note = [old[0], ("pkg/NOTE.md", "100644", "2"), old[2]]
        kept = [old[0], old[1], ("pkg/keep.md", "100644", "2")]

        def key(files, paths):
            return ci_steps.step_key(step, t, files, "t", paths, {})

        self.assertEqual(key(old, None), key(note, None))
        self.assertEqual(key(old, []), key(note, ["pkg/NOTE.md"]))
        self.assertNotEqual(key(old, None), key(kept, None))
        self.assertFalse(ci_steps.routed(step, ["pkg/NOTE.md"]))
        self.assertTrue(ci_steps.routed(step, ["pkg/keep.md"]))


if __name__ == "__main__":
    unittest.main()
