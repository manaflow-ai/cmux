#!/usr/bin/env python3
"""Unit tests for bit-exact anchor-window prefiltering in focused_tests.py
and python_tests_reading_changes.py (Wave 36)."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))
import focused_tests as ft  # noqa: E402


class FocusedTestsAnchorIndexTests(unittest.TestCase):
    def test_basename_candidate_index_matches_bruteforce_exactly_including_edge_cases(self) -> None:
        candidates = [
            ("scripts/ci/feat-parity-check.sh", ft.distinctive("scripts/ci/feat-parity-check.sh")),
            ("scripts/ci/run_ci_guards.py", ft.distinctive("scripts/ci/run_ci_guards.py")),
            ("ci/a.sh", ft.distinctive("ci/a.sh")),  # short slash prefix -> fallback_paths
            ("ci/ab", ft.distinctive("ci/ab")),  # no dot, short suffix -> fallback_paths
            ("scripts/ci/a.bcdefg", ft.distinctive("scripts/ci/a.bcdefg")),  # dot < 4 -> fallback_dists
            ("scripts/ci/abcdefg.x", ft.distinctive("scripts/ci/abcdefg.x")),  # dot+3 > len -> fallback_dists
            ("scripts/ci/dir with spaces/my-script.py", ft.distinctive("scripts/ci/dir with spaces/my-script.py")),
            ("scripts/ci/multi.dot.file.json", ft.distinctive("scripts/ci/multi.dot.file.json")),
        ]
        # Add 300 realistic synthetic candidates to exercise hash collisions & fan-out.
        for i in range(300):
            p = f"scripts/ci/mod_{i:03d}_helper.py"
            candidates.append((p, ft.distinctive(p)))

        texts = {
            "tests/t_empty.py": "",
            "tests/t_direct.py": 'run("scripts/ci/feat-parity-check.sh") and "ci/a.sh" and "ci/ab"',
            "tests/t_dist_only.py": 'prefix_run_ci_guards.py_suffix and x_a.bcdefg_y and abcdefg.x',
            "tests/t_spaces.py": 'open("scripts/ci/dir with spaces/my-script.py") and multi.dot.file.json',
            "tests/t_many.py": "\n".join(
                [f"import mod_{i:03d}_helper.py" for i in range(0, 300, 17)]
                + [f"path = 'scripts/ci/mod_{i:03d}_helper.py'" for i in range(5, 300, 29)]
            ),
            "scripts/ci/run_ci_guards.py": "run_ci_guards.py scripts/ci/run_ci_guards.py",  # self-exclusion check
        }

        idx = ft.BasenameCandidateIndex(candidates)
        for test_path, text in texts.items():
            expected = {
                cand_path
                for cand_path, dist_name in candidates
                if cand_path != test_path and (cand_path in text or (dist_name and dist_name in text))
            }
            actual = idx.match_text(text, exclude=test_path)
            self.assertEqual(actual, expected, f"mismatch for {test_path}")

    def test_corpus_window_index_matches_bruteforce_plan_lookup_exactly(self) -> None:
        corpus = {
            "tests/test_a.py": 'SCRIPT = "scripts/ci/feat-parity-check.sh"\n',
            "tests/test_b.py": 'ref = "run_ci_guards.py" # distinctive only\n',
            "tests/test_c.py": 'short = "ci/a.sh" and "ci/ab" and "a.bcdefg" and "abcdefg.x"\n',
            "tests/test_d.py": 'nothing relevant here\n',
            "scripts/ci/run_ci_guards.py": 'scripts/ci/run_ci_guards.py run_ci_guards.py\n',
        }
        paths = [
            "scripts/ci/feat-parity-check.sh",
            "scripts/ci/run_ci_guards.py",
            "ci/a.sh",
            "ci/ab",
            "scripts/ci/a.bcdefg",
            "scripts/ci/abcdefg.x",
            "scripts/ci/unreferenced_file.py",
            "docs/readme.md",
        ]
        idx = ft._CorpusWindowIndex(corpus)
        for path in paths:
            name = ft.distinctive(path)
            expected = [
                (test, path if path in text else name)
                for test, text in corpus.items()
                if test != path and (path in text or (name and name in text))
            ]
            actual = idx.tests_naming(path, name)
            self.assertEqual(sorted(actual), sorted(expected), f"mismatch for {path}")


if __name__ == "__main__":
    unittest.main()
