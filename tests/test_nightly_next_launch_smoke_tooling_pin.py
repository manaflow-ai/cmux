"""Keep the default-branch launch smoke's feed picker small and its tooling immutable."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import unittest

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/nightly-next-launch-smoke.yml"


class SmokeTooling(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        text = WORKFLOW.read_text(encoding="utf-8")
        cls.pick = text.split("\n  pick:\n", 1)[1].split("\n  smoke:\n", 1)[0]
        cls.smoke = text.split("\n  smoke:\n", 1)[1].split("\n  crashed:\n", 1)[0]
        cls.crashed = text.split("\n  crashed:\n", 1)[1].split("\n  record:\n", 1)[0]

    def test_picker_reads_only_its_helper_and_attribution(self):
        for key in ("sparse", "sparse-checkout"):
            match = re.search(rf"^          {key}: \|\n((?:^            [^\n]+\n)+)", self.pick, re.M)
            self.assertIsNotNone(match, key)
            self.assertEqual(set(match[1].split()), {
                "scripts/ci/nightly_next_launch_smoke.py",
                "scripts/ci/api_call_log",
                ".gitmodules",
            })

    def test_downstream_mirror_and_fallback_use_the_same_commit(self):
        self.assertIn("tooling_sha: " + "$" + "{{ steps.tooling-pin.outputs.sha }}", self.pick)
        for job in (self.smoke, self.crashed):
            self.assertEqual(job.count("ref: " + "$" + "{{ needs.pick.outputs.tooling_sha }}"), 2)
            self.assertNotIn("ref: " + "$" + "{{ env.TOOLING_REF }}", job)

    def test_actual_pin_shell_selects_the_successful_checkout_and_rejects_empty_or_bad_sha(self):
        pin = self.pick.split("id: tooling-pin\n", 1)[1]
        run = re.search(r"^        run: \|\n((?:^          [^\n]+\n)+)", pin, re.M)
        self.assertIsNotNone(run)
        script = textwrap.dedent(run[1])
        a, b = "a" * 40, "b" * 40
        for served, mirror, fallback, expected in (
            ("true", a, b, a),
            ("", a, b, b),
            ("false", "", b, b),
            ("true", "", b, None),
            ("", "", "", None),
            ("", "", "not-a-sha", None),
        ):
            with self.subTest(served=served, mirror=mirror, fallback=fallback):
                with tempfile.TemporaryDirectory() as tmp:
                    output = Path(tmp) / "out"
                    output.touch()
                    env = {**os.environ, "MIRROR_SERVED": served, "MIRROR_SHA": mirror,
                           "CHECKOUT_SHA": fallback, "GITHUB_OUTPUT": str(output)}
                    env.pop("BASH_ENV", None)
                    result = subprocess.run(["bash", "-c", script], env=env,
                                            capture_output=True, text=True)
                    if expected is None:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertEqual(output.read_text(), "")
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(output.read_text(), f"sha={expected}\n")


if __name__ == "__main__":
    unittest.main()
