"""base_red_excuse refuses a deterministic guard's red as the change's own before any base read, and names what the
guard said (DETERMINISTIC_GUARD_MARK). cmux#77559, 2026-12-08: an edit to the pinned scripts/ci/cmux-tui-test-target.sh
failed tests/test_scripts_ci_moved_to_cmux_infra.py with "[deterministic guard] ... edit it in manaflow-ai/cmux-infra",
and the refusal said only that the red base verdict's log "does not map one to one onto its steps", twice.

The fixture is that job's own log (job 147819239272, 'pr pipeline / linux'), cut to its routed-steps step."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "deterministic_guard_red_77559.log"
LOG = FIXTURE.read_text()
STEPS = [
    {"number": 1, "name": "Set up job", "conclusion": "success"},
    {"number": 2, "name": "Run the routed linux steps (ci/steps.toml)", "conclusion": "failure"},
    {"number": 3, "name": "Complete job", "conclusion": "success"},
]
JOB = {"id": 147819239272, "run_id": 48162493793, "name": "pr pipeline / linux", "conclusion": "failure",
       "head_sha": "765139ebc602c2e9c3b805ea2075d7b456d03613", "steps": STEPS}
SAID = ("[deterministic guard] scripts/ci/cmux-tui-test-target.sh is edited: edit it in manaflow-ai/cmux-infra "
        "(cmux/scripts/ci/cmux-tui-test-target.sh) and land it there")


class DeterministicGuardRed(unittest.TestCase):
    def test_names_the_guards_own_line_from_a_whole_log(self):
        said = bre.deterministic_guard_red(bre.UNPLACED, LOG)
        self.assertTrue(said.startswith(SAID), said)

    def test_names_it_from_a_placed_view(self):
        view = bre.failed_view(JOB, LOG, step_names=bre.STEP_NAMES_UNKNOWN, base=False)
        said = bre.deterministic_guard_red(view, LOG)
        self.assertIsNotNone(said)
        self.assertIn("edit it in manaflow-ai/cmux-infra", said)

    def test_none_without_the_mark(self):
        log = LOG.replace(bre.DETERMINISTIC_GUARD_MARK, "[guard]")
        self.assertIsNone(bre.deterministic_guard_red(bre.UNPLACED, log))

    def test_an_echoed_script_is_never_the_guards_red(self):
        # A step's source that quotes the mark is the runner's echo of it, never its output.
        log = ("2026-12-08T21:00:00.0000000Z ##[group]Run echo '[deterministic guard] x'\n"
               "2026-12-08T21:00:00.0000001Z echo '[deterministic guard] x'\n"
               "2026-12-08T21:00:00.0000002Z shell: /usr/bin/bash -e {0}\n"
               "2026-12-08T21:00:00.0000003Z ##[endgroup]\n"
               "2026-12-08T21:00:00.0000004Z ok\n")
        self.assertIsNone(bre.deterministic_guard_red(bre.UNPLACED, log))

    def test_read_head_refuses_it_before_any_base_read(self):
        class NoBase:
            def __getattr__(self, name):
                raise AssertionError(f"no read once the guard's red is named: github.{name}")
        saved = bre.lost_runner_log, bre.job_step_names, bre.checkout_death
        bre.lost_runner_log = lambda repo, name, job, github: LOG
        bre.job_step_names = lambda *a, **k: bre.STEP_NAMES_UNKNOWN
        bre.checkout_death = lambda *a, **k: None
        try:
            with self.assertRaises(bre.Refused) as caught:
                bre.read_head("manaflow-ai/cmux", "feat-cmux-next", JOB["head_sha"], JOB["name"], JOB, NoBase(),
                              {}, None)
        finally:
            bre.lost_runner_log, bre.job_step_names, bre.checkout_death = saved
        said = str(caught.exception)
        self.assertIn("deterministic guard's red", said)
        self.assertIn("edit it in manaflow-ai/cmux-infra", said)
        self.assertIn("the PR's own", said)
        self.assertNotIn("map one to one", said)


if __name__ == "__main__":
    unittest.main()
