"""nightly.yml decide: main's first attempt decides on the glaeda-route App's own read budget, in one job.

Until 2026-12-06 a separate decide-main job minted the token and decided, and decide forwarded its outputs, so every
15-minute tick waited for two one-job JIT VMs back to back; decide-main queued behind PR jobs on the shared secret JIT
label (p50 45.9 min) and every tick was cancelled before it decided. decide now mints the token itself.
"""
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
FORK = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "


def jobs() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]


def step(job: dict, step_id: str) -> dict:
    return next(s for s in job["steps"] if s.get("id") == step_id)


class DecideOnOneVm(unittest.TestCase):
    def test_no_decide_main_job(self) -> None:
        self.assertNotIn("decide-main", jobs())
        self.assertNotIn("needs", jobs()["decide"])

    def test_main_runs_on_the_literal_nightly_jit_label(self) -> None:
        # decide holds the route App key on main, so main's runner is a literal one-job JIT label no variable moves.
        runs_on = jobs()["decide"]["runs-on"]
        self.assertTrue(runs_on.startswith(FORK + "github.ref == 'refs/heads/main' && 'cmux-gcp-nightly-jit-x64' || "),
                        runs_on)
        self.assertNotIn("vars.", runs_on)

    def test_the_key_is_minted_only_on_mains_first_attempt(self) -> None:
        mint = step(jobs()["decide"], "read-token")
        self.assertEqual(mint["if"], "github.repository == 'manaflow-ai/cmux' && github.ref == 'refs/heads/main' "
                                     "&& github.run_attempt == 1 && vars.GLAEDA_ROUTE_APP_ID != ''")
        self.assertIs(mint.get("continue-on-error"), True)
        self.assertEqual(mint["with"]["permission-actions"], "read")
        self.assertEqual(mint["with"]["permission-contents"], "read")
        self.assertNotIn("permission-contents: write", yaml.safe_dump(mint))
        # Only the mint step names a secret.
        for s in jobs()["decide"]["steps"]:
            if s.get("id") != "read-token":
                self.assertNotIn("secrets.", yaml.safe_dump(s, width=100000), s.get("name"))

    def test_decide_reads_on_the_app_token_with_github_token_as_spare(self) -> None:
        decide = step(jobs()["decide"], "decide")
        self.assertNotIn("if", decide)
        self.assertNotIn("continue-on-error", decide)
        self.assertEqual(decide["with"]["github-token"], "${{ steps.read-token.outputs.token || github.token }}")
        self.assertEqual(decide["env"]["SPARE_READ_TOKEN"],
                         "${{ steps.read-token.outputs.token != '' && github.token || '' }}")
        script = decide["with"]["script"]
        self.assertEqual(script.count(".install("), 1)
        self.assertIn("spare: process.env.SPARE_READ_TOKEN ? getOctokit(process.env.SPARE_READ_TOKEN) : undefined",
                      script.splitlines()[0])

    def test_outputs_are_decides_own(self) -> None:
        for key, value in jobs()["decide"]["outputs"].items():
            self.assertEqual(value, f"${{{{ steps.decide.outputs.{key} }}}}", key)

    def test_the_tick_slot_is_kept(self) -> None:
        concurrency = jobs()["decide"]["concurrency"]
        self.assertEqual(concurrency["group"],
                         "${{ github.event_name == 'schedule' && github.ref == 'refs/heads/main' && "
                         "github.event.schedule != '17 */6 * * *' && 'nightly-main-tick-decide' || "
                         "format('nightly-decide-{0}', github.run_id) }}")
        self.assertIs(concurrency["cancel-in-progress"], False)


if __name__ == "__main__":
    unittest.main()
