#!/usr/bin/env python3
"""step_key reads a step's inputs through its `ignore` globs, as routed() does (CI v2 step 11).

Found by replaying 216 merged cmux PR heads: ios-kit's key moved for a SECURITY.md edit its route skips."""
from __future__ import annotations

import sys
import textwrap
import tomllib
import unittest
from dataclasses import replace
from pathlib import Path
from unittest import mock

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


class InputMatcherTest(unittest.TestCase):
    @staticmethod
    def reference(globs):
        patterns = [ci_steps.glob_pattern(g) for g in globs]
        return lambda path: any(p.match(path) for p in patterns)

    def test_literal_and_wildcard_matching_preserves_original_decisions(self) -> None:
        from itertools import combinations

        globs = ("literal.[x]", "a/b", "a/?", "**/target?.txt", "pkg/**",
                 "line\nbreak", "é.txt", "a\\b", "**/a.py")
        paths = ("", "literal.[x]", "literal.x", "a", "a/b", "a/b/c", "a/é",
                 "target1.txt", "nested/target2.txt", "target12.txt", "pkg/x/y",
                 "pkg", "line\nbreak", "line\nbreak\n", "é.txt", "a\\b",
                 "a.py", "deep/a.py", "a/b\n")
        for n in range(4):
            for subset in combinations(globs, n):
                expected = self.reference(subset)
                actual = ci_steps.input_matcher(iter(subset))
                self.assertEqual([actual(p) for p in paths], [expected(p) for p in paths],
                                 subset)

    def test_large_literal_map_compiles_only_the_wildcards(self) -> None:
        globs = [f"tests/generated/{i:04d}.py" for i in range(1200)]
        with mock.patch.object(ci_steps, "glob_pattern", wraps=ci_steps.glob_pattern) as compile_glob:
            match = ci_steps.input_matcher([*globs, "pkg/**", "test?.py"])
            self.assertTrue(match(globs[-1]))
            self.assertTrue(match("pkg/deep/file"))
            self.assertTrue(match("test1.py"))
            self.assertFalse(match("tests/generated/missing.py"))
        self.assertEqual(compile_glob.call_args_list, [mock.call("pkg/**"), mock.call("test?.py")])

    def test_route_and_real_and_shadow_keys_match_the_reference(self) -> None:
        t = table()
        step = replace(t.steps["s"], inputs=("literal.[x]", "pkg/**", "src/*.py"),
                       key="diff", key_inputs=("literal.[x]", "pkg/**"))
        files = [(p, "100644", str(i)) for i, p in enumerate(
            ("literal.[x]", "literal.x", "pkg/NOTE.md", "pkg/keep.md", "src/a.py",
             "src/deep/b.py", "other", "pkg/line\nbreak"))]
        paths = [p for p, _, _ in files]
        base = {p: "100644 old" for p in paths}

        def results():
            return ([ci_steps.routed(step, [p], pr_scope=narrow)
                     for narrow in (False, True) for p in paths],
                    ci_steps.step_key(step, t, files, "tree", paths, {}),
                    ci_steps.shadow_keys(step, t, files, "tree", paths, {}, {}, base))

        actual = results()
        with mock.patch.object(ci_steps, "input_matcher", side_effect=self.reference):
            self.assertEqual(actual, results())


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
