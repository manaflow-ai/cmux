"""nightly-next-prebuild builds on the warm builder the runner pick chose, never a runs-on literal.

Leo: "route the NIGHTLY build back to the host that has its DerivedData". The builder label is a pick
(tests/test_ci_runs_on_fallback.py), so pick-nightly-build-runner runs on a one-job nightly while the prebuild
is on, outputs `prebuild`, and the prebuild's runs-on reads it first, then the pool.
"""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"
POOL_TAIL = "vars.CI_NIGHTLY_ONLY_RUNNER || 'glaeda-nightly-only-m4pro' }}"


def jobs() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]


class PrebuildTakesThePick(unittest.TestCase):
    def test_prebuild_runs_on_reads_the_pick_then_the_pool(self) -> None:
        job = jobs()["nightly-next-prebuild"]
        self.assertIn("pick-nightly-build-runner", job["needs"])
        # an rc-dry branch or an rc_dry=intel dispatch on manaflow-ai keeps mac-std (feat-cmux-next's rc-dry route);
        # every other run takes the pick
        rc_dry = ("(startsWith(github.ref, 'refs/heads/rc-dry/') || startsWith(github.ref, 'refs/heads/rc/') && "
                  "!startsWith(github.ref, 'refs/heads/rc/v') || inputs.rc_dry == 'intel') && "
                  "github.repository_owner == 'manaflow-ai' && 'mac-std' || ")
        self.assertEqual(job["runs-on"], "${{ " + rc_dry + "needs.pick-nightly-build-runner.outputs.prebuild || " + POOL_TAIL)

    def test_the_pick_runs_on_a_one_job_nightly_while_the_prebuild_is_on(self) -> None:
        pick = jobs()["pick-nightly-build-runner"]
        self.assertIn("(needs.decide.outputs.one_job != 'true' || vars.NIGHTLY_NEXT_PREBUILD == 'on')", pick["if"])
        self.assertTrue(str(pick.get("continue-on-error")).strip().startswith("${{ !inputs.verify_xcode_27_2"),
                        "a failed pick must never hold the prebuild")

    def test_prebuild_output_is_the_first_attempt_one_job_pick_and_owned_stays_off_it(self) -> None:
        outputs = jobs()["pick-nightly-build-runner"]["outputs"]
        self.assertEqual(outputs["prebuild"], "${{ needs.decide.outputs.one_job == 'true' && github.run_attempt == 1 "
                                              "&& steps.pick.outputs.owned || '' }}")
        self.assertTrue(outputs["owned"].startswith("${{ needs.decide.outputs.one_job != 'true' && "), outputs["owned"])

    def test_the_prebuild_never_waits_on_a_pick_result(self) -> None:
        condition = jobs()["nightly-next-prebuild"]["if"]
        self.assertTrue(condition.startswith("!cancelled()"))
        self.assertNotIn("pick-nightly-build-runner.result", condition)


if __name__ == "__main__":
    unittest.main()
