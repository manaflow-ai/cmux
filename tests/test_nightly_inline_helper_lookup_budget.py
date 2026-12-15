#!/usr/bin/env python3
"""Keep optional historical helper lookup bounded on already-admitted builders."""
import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand

ROOT = Path(__file__).resolve().parents[1]


class InlineHelperLookupBudget(unittest.TestCase):
    def test_inline_builders_have_a_shorter_optional_lookup(self):
        jobs = yaml.safe_load(expand((ROOT / ".github/workflows/nightly.yml").read_text()))["jobs"]

        def lookup(job):
            return next(s for s in jobs[job]["steps"] if s.get("id") == "reuse")

        separate = lookup("resolve-nightly-ghostty-cli-helper")
        self.assertEqual(separate["timeout-minutes"], 5)
        self.assertEqual(separate["env"]["CMUX_ARTIFACT_RETRY_BUDGET_SECONDS"], "240")
        for name in ("nightly-next-prebuild", "nightly-next-hedge"):
            with self.subTest(job=name):
                inline = lookup(name)
                self.assertEqual(inline["timeout-minutes"], 1)
                self.assertEqual(inline["env"]["CMUX_ARTIFACT_RETRY_BUDGET_SECONDS"], "20")
                self.assertIs(inline["continue-on-error"], True)
                self.assertEqual(inline["if"], separate["if"])
                self.assertEqual(inline["run"], separate["run"])
                for key in ("GH_TOKEN", "GH_TOKEN_SPARES", "BUILD_SHA", "NIGHTLY_COMPILE_ARCHS"):
                    self.assertEqual(inline["env"][key], separate["env"][key])
                build = next(s for s in jobs[name]["steps"] if s.get("name") == "Build Ghostty CLI helper")
                self.assertIn("steps.reuse.outputs.hit != 'true'", build["if"])
        self.assertEqual(lookup("nightly-next-one"), separate)


if __name__ == "__main__":
    unittest.main()
