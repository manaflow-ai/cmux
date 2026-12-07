"""scripts/ci/nightly_next_hedge_place.py: the hedge compile goes where nightly-next-one is not."""
from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly_next_hedge_place.py"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"

sys.path.insert(0, str(SCRIPT.parent))
spec = importlib.util.spec_from_file_location("nightly_next_hedge_place", SCRIPT)
place_mod = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(place_mod)

ULTRA = '["glaeda-trusted-next-signing","glaeda-runner-ultra1-glaeda"]'
CMUX15 = '["glaeda-trusted-next-signing","glaeda-runner-cmux15-glaeda"]'


def jobs(runner: str = "", status: str = "queued") -> dict:
    return {"jobs": [{"name": "decide", "runner_name": "cmux30-glaeda", "status": "completed"},
                     {"name": "nightly-next-one", "runner_name": runner, "status": status}]}


class Place(unittest.TestCase):
    def test_keeps_the_hedge_pick_when_the_build_is_elsewhere(self):
        self.assertEqual(place_mod.place("cmux30", "cmux15", CMUX15, "ultra1", ULTRA)[:2], ("ultra1", ULTRA))

    def test_build_on_the_hedge_mac_moves_the_hedge_to_the_build_pick(self):
        # run 47196140840: the build landed on ultra1, the hedge's Mac, and waited 496 s for its own hedge.
        self.assertEqual(place_mod.place("ultra1", "cmux15", CMUX15, "ultra1", ULTRA)[:2], ("cmux15", CMUX15))

    def test_no_hedge_when_no_other_picked_mac(self):
        self.assertEqual(place_mod.place("ultra1", "ultra1", ULTRA, "ultra1", ULTRA)[:2], ("", ""))
        fallback = '["glaeda-trusted-next-signing"]'
        self.assertEqual(place_mod.place("ultra1", "cmux15", fallback, "ultra1", ULTRA)[:2], ("", ""))

    def test_a_label_alone_is_never_a_hedge_pin(self):
        self.assertFalse(place_mod.runner_pin('["glaeda-trusted-next-signing"]'))
        self.assertFalse(place_mod.runner_pin('["macos-26","glaeda-runner-ultra1-glaeda"]'))
        self.assertTrue(place_mod.runner_pin(ULTRA))


class Wait(unittest.TestCase):
    def run_main(self, answers, env_extra=None):
        calls = []

        def get(path):
            calls.append(path)
            answer = answers[min(len(calls), len(answers)) - 1]
            if isinstance(answer, Exception):
                raise answer
            return answer
        with tempfile.NamedTemporaryFile("r+", suffix=".out") as out:
            env = {"GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "7", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_OUTPUT": out.name,
                   "PICK": json.dumps({"host": "cmux15", "pin": CMUX15, "hedge_host": "ultra1", "hedge_pin": ULTRA,
                                       "attempt": "2"}),
                   **(env_extra or {})}
            self.assertEqual(place_mod.main(env, get=get, sleep=lambda _s: None), 0)
            values = dict(line.split("=", 1) for line in out.read().splitlines())
        return values, calls

    def test_waits_until_the_build_has_a_runner(self):
        values, calls = self.run_main([jobs(), jobs(), jobs("ultra1-glaeda-1", "in_progress")])
        self.assertEqual((values["host"], values["pin"]), ("cmux15", CMUX15))
        self.assertEqual(len(calls), 3)
        self.assertTrue(all(c.startswith("repos/o/r/actions/runs/7/attempts/2/jobs") for c in calls))

    def test_build_skipped_means_no_hedge(self):
        values, _ = self.run_main([jobs("", "completed")])
        self.assertEqual(values["host"], "")
        self.assertTrue(values["reason"].startswith("no hedge"))

    def test_failed_reads_mean_no_hedge_and_a_green_job(self):
        values, calls = self.run_main([OSError("boom")])
        self.assertEqual((values["host"], values["pin"]), ("", ""))
        self.assertEqual(len(calls), place_mod.MAX_FAILED_READS)

    def test_a_missing_pick_means_no_hedge(self):
        values, _ = self.run_main([jobs("ultra1-glaeda-1", "in_progress")], {"PICK": "not json"})
        self.assertEqual((values["host"], values["pin"]), ("", ""))

    def test_still_queued_after_the_wait_means_no_hedge(self):
        ticks = iter(range(0, 10_000, 100))
        found, why = place_mod.wait_for_one(lambda _p: jobs(), "o/r", "7", "1", sleep=lambda _s: None,
                                            clock=lambda: next(ticks))
        self.assertEqual(found, "")
        self.assertIn("no runner", why)


class Wiring(unittest.TestCase):
    def test_hedge_runs_on_the_placed_pin_after_the_placement(self):
        text = WORKFLOW.read_text()
        hedge = text[text.index("\n  nightly-next-hedge:\n"):text.index("\n  nightly-next-hedge-verdict:\n")]
        self.assertIn("place-nightly-next-hedge", hedge.split("needs:", 1)[1].split("\n", 1)[0])
        self.assertIn("needs.place-nightly-next-hedge.outputs.pin", hedge)
        self.assertNotIn("outputs.hedge_pin)", hedge)
        place_job = text[text.index("\n  place-nightly-next-hedge:\n"):]
        place_job = place_job[:place_job.index("\n  nightly-next-hedge:\n")]
        self.assertIn("nightly_next_hedge_place.py", place_job)
        self.assertIn("actions: read", place_job)
        self.assertIn("toJSON(needs.pick-nightly-next-signer.outputs)", place_job)

    def test_the_pick_runs_beside_resolve(self):
        text = WORKFLOW.read_text()
        job = text[text.index("\n  pick-nightly-next-signer:\n"):]
        job = job[:job.index("\n  nightly-next-pkg:\n")]
        needs = job.split("needs:", 1)[1].split("\n", 1)[0]
        self.assertNotIn("resolve-nightly-cmux-tui-client", needs)
        one = text[text.index("\n  nightly-next-one:\n"):]
        one = one[:one.index("\n    runs-on:")]
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.superseded != 'true'", one)


if __name__ == "__main__":
    unittest.main()
