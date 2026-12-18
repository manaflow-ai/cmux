#!/usr/bin/env python3
"""Dispatch changes queue order only, including on a partial route with a failing guard."""
from __future__ import annotations

import contextlib
import io
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import nightly_guard_steps as guards  # noqa: E402


class GuardOrder(unittest.TestCase):
    def test_priority_preserves_identity_and_small_pools(self):
        slow = "Validate the nightly-next fresh-home launch smoke harness"
        steps = [SimpleNamespace(name=n) for n in ("new", "b", "c", "d", slow)]
        for jobs in (1, 2, 3, 5):
            self.assertEqual(guards.dispatch(steps, jobs), list(enumerate(steps)))
        self.assertEqual(guards.dispatch(steps, 4), [(4, steps[4]), *enumerate(steps[:4])])

    def test_partial_route_runs_each_selected_guard_once_and_names_failure(self):
        names = ["a", "b", "c", "d", "Validate the nightly-next fresh-home launch smoke harness"]
        steps = [SimpleNamespace(name=n) for n in [*names, "unselected"]]
        calls = []

        def run(step, root, env, log):
            calls.append((step.name, log.name, log.parent))
            return (7, "failed b") if step.name == "b" else (0, "")

        out = io.StringIO()
        with patch.object(guards, "release_notary_steps", return_value=steps), \
                patch.object(guards, "pick", return_value=dict.fromkeys(names, "selected")), \
                patch.object(guards.run_ci_guards, "run_step", side_effect=run), \
                contextlib.redirect_stdout(out):
            self.assertEqual(guards.main(["--jobs", "4", "--paths-file", ""]), 1)
        self.assertCountEqual([(n, f) for n, f, _ in calls], [(n, f"{i}.log") for i, n in enumerate(names)])
        self.assertTrue(all(not parent.exists() for _, _, parent in calls))
        self.assertIn("nightly guards: 1 red: b", out.getvalue())


if __name__ == "__main__":
    unittest.main()
