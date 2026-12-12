"""scripts/ci/nightly_next_hedge_place.py: the hedge compile goes where nightly-next-one is not."""
from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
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
CMUX75 = '["glaeda-trusted-next-signing","glaeda-runner-cmux75-glaeda"]'
OBSERVED = datetime(2026, 12, 7, 21, 57, tzinfo=timezone.utc)


def jobs(runner: str = "", status: str = "queued", *, steps=(), conclusion=None) -> dict:
    return {"jobs": [{"name": "decide", "runner_name": "cmux90-glaeda", "status": "completed"},
                     {"name": "nightly-next-one", "runner_name": runner, "status": status,
                      "steps": list(steps), "conclusion": conclusion}]}


def phase(name: str, *, age: int = 0, conclusion=None) -> dict:
    return {"name": name, "status": "completed" if conclusion else "in_progress", "conclusion": conclusion,
            "started_at": (OBSERVED - timedelta(seconds=age)).isoformat()}


class Place(unittest.TestCase):
    def test_keeps_the_hedge_pick_when_the_build_is_elsewhere(self):
        self.assertEqual(place_mod.place("cmux90", "cmux75", CMUX75, "cloud-mac-1", ULTRA)[:2], ("cloud-mac-1", ULTRA))

    def test_build_on_the_hedge_mac_moves_the_hedge_to_the_build_pick(self):
        # run 47196140840: the build landed on cloud-mac-1, the hedge's Mac, and waited 496 s for its own hedge.
        self.assertEqual(place_mod.place("cloud-mac-1", "cmux75", CMUX75, "cloud-mac-1", ULTRA)[:2], ("cmux75", CMUX75))

    def test_no_hedge_when_no_other_picked_mac(self):
        self.assertEqual(place_mod.place("cloud-mac-1", "cloud-mac-1", ULTRA, "cloud-mac-1", ULTRA)[:2], ("", ""))
        fallback = '["glaeda-trusted-next-signing"]'
        self.assertEqual(place_mod.place("cloud-mac-1", "cmux75", fallback, "cloud-mac-1", ULTRA)[:2], ("", ""))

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
                   "PICK": json.dumps({"host": "cmux75", "pin": CMUX75, "hedge_host": "cloud-mac-1", "hedge_pin": ULTRA,
                                       "attempt": "2"}),
                   **(env_extra or {})}
            self.assertEqual(place_mod.main(env, get=get, sleep=lambda _s: None), 0)
            values = dict(line.split("=", 1) for line in out.read().splitlines())
        return values, calls

    def test_waits_for_the_build_and_hedges_after_a_release_failure(self):
        release = place_mod.RELEASE_STEP
        running = {"name": release, "status": "in_progress"}
        values, calls = self.run_main([
            jobs(), jobs("cloud-mac-1-glaeda-1", "in_progress", steps=[running]),
            jobs("cloud-mac-1-glaeda-1", "in_progress", steps=[phase(release, conclusion="failure")]),
        ])
        self.assertEqual((values["host"], values["pin"]), ("cmux75", CMUX75))
        self.assertIn("failed Build nightly app", values["reason"])
        self.assertEqual(len(calls), 3)
        self.assertTrue(all(c.startswith("repos/o/r/actions/runs/7/attempts/2/jobs") for c in calls))

    def test_successful_release_or_prebuilt_install_skips_the_duplicate_compile(self):
        for passed in (place_mod.RELEASE_STEP, place_mod.PREBUILT_STEP):
            with self.subTest(passed=passed):
                primary = jobs("cloud-mac-1-glaeda-1", "in_progress", steps=[phase(passed, conclusion="success")])
                values, _ = self.run_main([primary])
                self.assertEqual((values["host"], values["pin"]), ("", ""))
                self.assertIn(f"passed {passed}", values["reason"])

    def test_normal_release_durations_still_wait_until_the_compile_passes(self):
        # Healthy runs 47911684381 and 47925646469 took 19m05s and 8m06s in this phase.
        for elapsed in (19 * 60 + 5, 8 * 60 + 6):
            with self.subTest(elapsed=elapsed):
                job = jobs("cloud-mac-1-glaeda-1", "in_progress", steps=[phase(place_mod.RELEASE_STEP, age=elapsed)])
                self.assertEqual(place_mod.primary_progress(place_mod.primary_job(job), OBSERVED), ("wait", ""))

    def test_stalled_runner_or_compile_is_diagnosed_before_the_primary_ends(self):
        for stalled, limit in (("Set up runner", place_mod.SETUP_STALL_SECONDS),
                               (place_mod.RELEASE_STEP, place_mod.BUILD_STALL_SECONDS)):
            with self.subTest(stalled=stalled):
                primary = jobs("cloud-mac-1-glaeda-1", "in_progress", steps=[phase(stalled, age=limit)])
                host, why = place_mod.wait_for_one(lambda _p: primary, "o/r", "7", "2", now=lambda: OBSERVED)
                self.assertEqual(host, "cloud-mac-1")
                self.assertIn(f"still in {stalled}", why)

    def test_failed_signing_after_healthy_release_skips_the_hedge(self):
        primary = jobs("cloud-mac-1-glaeda-1", "completed", conclusion="failure", steps=[
            phase(place_mod.RELEASE_STEP, conclusion="success"), phase("Codesign apps", conclusion="failure"),
        ])
        values, _ = self.run_main([primary])
        self.assertEqual((values["host"], values["pin"]), ("", ""))
        self.assertIn("passed Build nightly app", values["reason"])

    def test_cancelled_primary_skips_even_with_a_failed_compile_step(self):
        primary = jobs("cloud-mac-1-glaeda-1", "completed", conclusion="cancelled", steps=[
            phase(place_mod.RELEASE_STEP, conclusion="failure"),
        ])
        values, _ = self.run_main([primary])
        self.assertEqual((values["host"], values["pin"]), ("", ""))
        self.assertIn("cancelled", values["reason"])

    def test_no_hedge_when_no_progress_data_arrives_before_the_deadline(self):
        ticks = iter([0, 30, place_mod.OBSERVE_SECONDS])
        primary = jobs("cloud-mac-1-glaeda-1", "in_progress")
        host, why = place_mod.wait_for_one(lambda _p: primary, "o/r", "7", "2", sleep=lambda _s: None,
                                          clock=lambda: next(ticks))
        self.assertEqual(host, "")
        self.assertIn("no diagnostic stall", why)

    def test_observing_one_attempt_stays_within_the_previous_read_budget(self):
        elapsed = 0
        reads = []

        def get(path):
            reads.append(path)
            if elapsed < place_mod.WAIT_SECONDS:
                return jobs()
            return jobs("cloud-mac-1-glaeda-1", "in_progress")

        def sleep(seconds):
            nonlocal elapsed
            elapsed += seconds

        host, _ = place_mod.wait_for_one(get, "o/r", "7", "2", sleep=sleep, clock=lambda: elapsed)
        self.assertEqual(host, "")
        self.assertEqual(elapsed, place_mod.OBSERVE_SECONDS)
        self.assertLessEqual(len(reads), 1 + 600 // 15)

    def test_build_skipped_means_no_hedge(self):
        values, _ = self.run_main([jobs("", "completed")])
        self.assertEqual(values["host"], "")
        self.assertTrue(values["reason"].startswith("no hedge"))

    def test_failed_reads_mean_no_hedge_and_a_green_job(self):
        values, calls = self.run_main([OSError("boom")])
        self.assertEqual((values["host"], values["pin"]), ("", ""))
        self.assertEqual(len(calls), place_mod.MAX_FAILED_READS)

    def test_a_missing_pick_means_no_hedge(self):
        values, _ = self.run_main([jobs("cloud-mac-1-glaeda-1", "completed", conclusion="failure")],
                                  {"PICK": "not json"})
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
        verdict = text[text.index("\n  nightly-next-hedge-verdict:\n"):]
        self.assertIn("needs.nightly-next-hedge.result != 'skipped'", verdict.split("steps:", 1)[0])

    def test_the_pick_waits_for_resolve_and_skips_a_superseded_source(self):
        # The signer split (#77359, #77761): the compile runs on the nightly build pool, so the pick no longer races
        # resolve for a signer; it waits for it and picks no Mac for a source already published or superseded.
        text = WORKFLOW.read_text()
        job = text[text.index("\n  pick-nightly-next-signer:\n"):]
        job = job[:job.index("\n  nightly-next-pkg:\n")]
        needs = job.split("needs:", 1)[1].split("\n", 1)[0]
        self.assertIn("resolve-nightly-cmux-tui-client", needs)
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.superseded != 'true'", job)
        one = text[text.index("\n  nightly-next-one:\n"):]
        one = one[:one.index("\n    runs-on:")]
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.superseded != 'true'", one)


class Reader(unittest.TestCase):
    """The poll reads on the CI pool's hours first and falls back to the job token only when every pool refuses."""

    def run_reader(self, answers):
        import io
        import urllib.error
        from unittest import mock
        seen = []

        def fake(request, *_a, **_k):
            token = request.get_header("Authorization").split()[-1]
            seen.append(token)
            code = answers.get(token, 200)
            if code != 200:
                raise urllib.error.HTTPError(request.full_url, code, "refused", {}, io.BytesIO(b"{}"))
            return 200, b'{"jobs": []}', {}
        with mock.patch.object(place_mod.gh_http, "request", side_effect=fake):
            get = place_mod.reader(place_mod.read_tokens({"POOL_TOKENS": "pool1 pool2", "GITHUB_TOKEN": "job"}))
            self.assertEqual(get("repos/o/r/actions/runs/1/attempts/1/jobs"), {"jobs": []})
            self.assertEqual(get("repos/o/r/actions/runs/1/attempts/1/jobs"), {"jobs": []})
        return seen

    def test_pool_token_first(self):
        self.assertEqual(self.run_reader({}), ["pool1", "pool1"])

    def test_spent_pool_moves_on_and_job_token_is_last(self):
        self.assertEqual(self.run_reader({"pool1": 403, "pool2": 429}), ["pool1", "pool2", "job", "job"])

    def test_no_pool_reads_on_the_job_token(self):
        self.assertEqual(place_mod.read_tokens({"GITHUB_TOKEN": "job"}), ["job"])

    def test_workflow_passes_the_pool(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        step = text[text.index("place-nightly-next-hedge:"):text.index("nightly_next_hedge_place.py")]
        self.assertIn("POOL_TOKENS: *pool-tokens", step)


if __name__ == "__main__":
    unittest.main()
