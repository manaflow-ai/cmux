#!/usr/bin/env python3
"""python3 -m unittest discover -s scripts/ci/tests -p test_fleet_compile_result.py"""
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import fleet_compile_result as f  # noqa: E402

SHA = "a" * 40
REPO = "manaflow-ai/cmux"


def rec(state, **kw):
    r = {"sha": SHA, "repo": REPO, "recipe_version": 2, "configuration": "release-onone", "state": state}
    r.update(kw)
    return r


class Clock:
    def __init__(self):
        self.t = 0.0

    def now(self):
        return self.t

    def sleep(self, s):
        self.t += s


def run(answers, wait=1500, no_record=600, per_read=5, queued_max=0, phase=""):
    """answers: list of (code, body[, Retry-After[, seconds the read takes]]), the last repeated."""
    clock = Clock()
    urls = []

    def fetch(url, timeout):
        urls.append(url)
        answer = answers[min(len(urls) - 1, len(answers) - 1)]
        clock.t += answer[3] if len(answer) > 3 else per_read
        return answer[:3]

    word, why = f.read(SHA, REPO, "12", wait, no_record, fetch=fetch, now=clock.now, sleep=clock.sleep,
                       queued_max=queued_max, phase=phase)
    return word, why, urls, clock.t


class ReadTest(unittest.TestCase):
    def test_cli_passes_down_after_override_to_read(self):
        original = f.read
        captured = {}

        def fake_read(*args, **kwargs):
            captured.update(kwargs)
            return "none", "test"

        try:
            f.read = fake_read
            with mock.patch("sys.stdout"):
                f.main(["--sha", SHA, "--repo", REPO, "--down-after", "17"])
        finally:
            f.read = original
        self.assertEqual(captured["down_after"], 17)

    def test_pass_and_fail_are_verdicts(self):
        self.assertEqual(run([(200, rec("pass"))])[0], "pass")
        self.assertEqual(run([(200, rec("fail"))])[0], "fail")

    def test_running_then_pass_waits_for_it(self):
        word, _, urls, _ = run([(404, None), (200, rec("running")), (200, rec("pass"))])
        self.assertEqual(word, "pass")
        self.assertEqual(len(urls), 3)
        self.assertIn("pr=12", urls[0])

    def test_each_hold_stays_under_the_gateway_limit(self):
        _, _, urls, _ = run([(404, None), (200, rec("running")), (200, rec("pass"))], wait=1500)
        holds = [int(u.rsplit("wait=", 1)[1]) for u in urls]
        self.assertTrue(holds and max(holds) <= 90, holds)

    def test_no_record_hands_back_to_the_compile(self):
        word, why, _, t = run([(404, None)], no_record=600)
        self.assertEqual(word, "none")
        self.assertIn("no record", why)
        self.assertLess(t, 700)

    def test_a_running_record_is_waited_for_past_the_no_record_bound(self):
        word, why, _, t = run([(200, rec("running"))], wait=1500, no_record=60)
        self.assertEqual(word, "pending")
        self.assertIn("no verdict in 1500", why)
        self.assertGreaterEqual(t, 1490)

    def test_a_record_queued_past_queued_max_hands_back_to_the_compile(self):
        word, why, _, t = run([(200, rec("queued"))], wait=1200, no_record=60, queued_max=180)
        self.assertEqual(word, "none")
        self.assertIn("stayed queued", why)
        self.assertLess(t, 300)

    def test_a_running_record_is_still_waited_for_with_queued_max(self):
        word, _, _, t = run([(200, rec("queued")), (200, rec("running"))], wait=1200, no_record=60, queued_max=180)
        self.assertEqual(word, "pending")
        self.assertGreaterEqual(t, 1190)

    def test_queued_then_running_then_pass_is_the_verdict(self):
        word, _, _, _ = run([(200, rec("queued")), (200, rec("running")), (200, rec("pass"))], queued_max=180)
        self.assertEqual(word, "pass")

    def test_without_queued_max_a_queued_record_waits_all_of_wait(self):
        word, _, _, t = run([(200, rec("queued"))], wait=1200, no_record=60)
        self.assertEqual(word, "pending")
        self.assertGreaterEqual(t, 1190)

    def test_a_deadline_after_a_lost_record_is_none_not_pending(self):
        # cmux#67148 read "none (... (tip check running))" at the deadline and went red: running is pending, but a
        # deadline whose newest read found no record (or no service) still has no verdict.
        word, _, _, _ = run([(200, rec("running")), (404, None)], wait=600, no_record=60)
        self.assertEqual(word, "none")

    def test_a_record_that_goes_away_ends_at_the_no_record_bound(self):
        # hosted#1534: a record seen once, then 404 on every read, held fleet/test-compile its whole 3600 s.
        word, why, _, t = run([(200, rec("running")), (404, None)], wait=3600, no_record=120)
        self.assertEqual(word, "none")
        self.assertIn("went away", why)
        self.assertLess(t, 300)

    def test_a_record_that_comes_back_is_still_waited_for(self):
        answers = [(200, rec("running")), (404, None), (404, None), (200, rec("running")), (200, rec("pass"))]
        word, _, _, _ = run(answers, wait=3600, no_record=120)
        self.assertEqual(word, "pass")

    def test_service_down_two_minutes_hands_back(self):
        word, why, _, t = run([(530, None)])
        self.assertEqual(word, "none")
        self.assertIn("down", why)
        self.assertLess(t, 200)

    def test_a_controller_that_does_not_answer_is_down_within_one_cdn_timeout(self):
        # 2026-11-23 10:34Z, job 137633284444: every read ended in the CDN's 524 at about 100 s; the old bound,
        # counted from the end of the first failed read, said "none" after 383 s, and the compile then waited
        # 5 min more on the same controller.
        word, why, urls, t = run([(524, None, None, 100)])
        self.assertEqual(word, "down")
        self.assertIn("524", why)
        self.assertEqual(len(urls), 1)
        self.assertLessEqual(t, 100)

    def test_a_read_that_times_out_is_down_too(self):
        word, why, _, t = run([(f.NO_ANSWER, None, None, 75)])
        self.assertEqual(word, "down")
        self.assertLessEqual(t, 75 + 30 + 75)

    def test_a_service_that_cannot_be_reached_compiles_as_before(self):
        # The tunnel down (530) or no connection says nothing of the controller's own address.
        for code in (530, 502, 0):
            word, why, _, t = run([(code, None, None, 1)])
            self.assertEqual(word, "none", code)
            self.assertIn("results service down", why)
            self.assertLess(t, 100)

    def test_down_only_when_every_failed_read_went_unanswered(self):
        self.assertEqual(run([(530, None, None, 1), (524, None, None, 100)])[0], "none")

    def test_one_524_then_an_answer_is_a_blip(self):
        word, _, _, _ = run([(524, None, None, 40), (200, rec("pass"), None, 1)])
        self.assertEqual(word, "pass")

    def test_too_many_waiters_is_an_answer_not_an_outage(self):
        word, _, urls, _ = run([(429, None, None, 1)] * 3 + [(200, rec("pass"), None, 1)])
        self.assertEqual(word, "pass")
        self.assertEqual(len(urls), 4)

    def test_a_held_read_stays_inside_the_cdn_bound(self):
        # The CDN ends a request with no answer at 100 s; the service holds a pending read for its wait.
        _, _, urls, _ = run([(200, rec("running"))], wait=900, no_record=300)
        holds = {int(u.rsplit("wait=", 1)[1]) for u in urls}
        self.assertLessEqual(max(holds), 60)

    def test_busy_is_pending_not_down(self):
        # hq#24624: job 138782761400 read the service's 429 (long-poll slots full) as "down" after two minutes and
        # failed closed. Busy answers keep waiting, honouring Retry-After, and the verdict that follows stands.
        for code in (429, 503):
            word, why, urls, t = run([(code, None, 20)] * 12 + [(200, rec("fail"))])
            self.assertEqual(word, "fail", (code, why))
            self.assertEqual(len(urls), 13)
            self.assertGreater(t, 120)  # past the old service-down bound

    def test_busy_backs_off_by_retry_after(self):
        clock, sleeps = Clock(), []

        def fetch(url, timeout):
            clock.t += 1
            return (429, None, 45) if len(sleeps) < 2 else (200, rec("pass"))

        def sleep(s):
            sleeps.append(s)
            clock.sleep(s)

        word, _ = f.read(SHA, REPO, "12", 1500, 600, fetch=fetch, now=clock.now, sleep=sleep)
        self.assertEqual(word, "pass")
        self.assertEqual(sleeps, [45, 45])

    def test_only_rust_fast_gate_has_short_busy_budget(self):
        answers = [(503, None, 120)]
        for phase in set(f.PHASES) - {"fast-compile-rust"}:
            with self.subTest(phase=phase):
                word, _, _, t = run(answers, wait=1200, per_read=0, phase=phase)
                self.assertEqual((word, t), ("none", 960))
        word, why, urls, t = run(answers, wait=1200, no_record=60, queued_max=180, per_read=0,
                                 phase="fast-compile-rust")
        self.assertEqual((word, t, len(urls)), ("none", 180, 2))
        self.assertIn("busy for 180 s", why)

    def test_transient_error_does_not_reset_short_busy_budget(self):
        answers = [(503, None, 120), (502, None), (429, None, 120)]
        word, why, _, t = run(answers, wait=1200, per_read=0, phase="fast-compile-rust")
        self.assertEqual((word, t), ("none", 180))
        self.assertIn("busy for 180 s", why)

    def test_busy_does_not_trigger_short_fallback_after_running(self):
        phase = "fast-compile-rust"
        answers = [(200, rec("running", configuration=phase)), *([(503, None, 60)] * 4),
                   (200, rec("fail", configuration=phase))]
        word, _, _, t = run(answers, wait=1200, per_read=0, phase=phase)
        self.assertEqual((word, t), ("fail", 270))

    def test_busy_without_retry_after_backs_off_to_two_minutes(self):
        clock, sleeps = Clock(), []

        def fetch(url, timeout):
            return 429, None

        def sleep(s):
            sleeps.append(s)
            clock.sleep(s)

        word, why = f.read(SHA, REPO, "12", 1500, 600, fetch=fetch, now=clock.now, sleep=sleep)
        self.assertEqual(word, "none")
        self.assertIn("busy for 900", why)  # a service that is only ever busy is down after all, still fail-closed
        self.assertEqual(sleeps[:4], [30, 60, 120, 120])

    def test_a_pending_answer_with_retry_after_waits_that_long(self):
        clock, sleeps = Clock(), []
        answers = [(200, rec("running"), 20), (200, rec("pass"), None)]

        def fetch(url, timeout):
            return answers[min(len(sleeps), 1)]

        def sleep(s):
            sleeps.append(s)
            clock.sleep(s)

        self.assertEqual(f.read(SHA, REPO, "12", 1500, 600, fetch=fetch, now=clock.now, sleep=sleep)[0], "pass")
        self.assertEqual(sleeps, [20])

    def test_a_true_outage_still_fails_closed_after_two_minutes(self):
        for answer in ((0, None, None), (530, None, None), (502, None, 10)):
            word, why, _, t = run([answer])
            self.assertEqual(word, "none", answer)
            self.assertIn("down", why)
            self.assertLess(t, 200)

    def test_a_red_carries_its_reason(self):
        # hq#24624: job 138783104536 said only "tip check fail:".
        why = run([(200, rec("fail", reason="build fleet job j1: A.swift:1:2: error: nope"))])[1]
        self.assertEqual(why, "tip check fail: build fleet job j1: A.swift:1:2: error: nope")
        self.assertEqual(run([(200, rec("fail"))])[1], "tip check fail")

    def test_retry_after_parses_seconds_only(self):
        self.assertEqual(f.retry_after({"Retry-After": "20"}), 20)
        self.assertEqual(f.retry_after({"Retry-After": "9999"}), f.RETRY_AFTER_MAX)
        self.assertIsNone(f.retry_after({"Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"}))
        self.assertIsNone(f.retry_after({}))
        self.assertIsNone(f.retry_after(None))

    def test_a_record_for_another_head_or_recipe_is_never_a_verdict(self):
        for bad in (rec("pass", sha="b" * 40), rec("pass", repo="x/y"), rec("pass", recipe_version=1),
                    rec("pass", configuration="debug"), rec("unavailable"), "junk"):
            self.assertEqual(run([(200, bad)])[0], "none", bad)


    def test_a_superseded_push_tip_is_its_own_word_at_once(self):
        # The controller checks the newest feat-cmux-next push tip instead (2026-11-22 05-09Z: 97 push-tip
        # checks for 120 pushes, each queued by its own push run's read).
        word, why, urls, t = run([(200, rec("superseded", superseded_by="b" * 40))])
        self.assertEqual(word, "superseded")
        self.assertIn("b" * 40, why)
        self.assertEqual(len(urls), 1)

    def test_the_app_debug_phase_reads_only_the_debug_record(self):
        def phase_run(body):
            clock, urls = Clock(), []

            def fetch(url, timeout):
                urls.append(url)
                clock.t += 5
                return 200, body

            word, _ = f.read(SHA, REPO, "12", 600, 300, fetch=fetch, now=clock.now, sleep=clock.sleep,
                             phase="app-debug")
            return word, urls

        word, urls = phase_run(rec("pass", configuration="debug"))
        self.assertEqual(word, "pass")
        self.assertIn("phase=app-debug", urls[0])
        self.assertIn("pr=12", urls[0])
        self.assertEqual(phase_run(rec("fail", configuration="debug"))[0], "fail")
        # The land Release's record never answers the Debug phase, nor the other way round.
        self.assertEqual(phase_run(rec("pass"))[0], "none")
        self.assertNotIn("phase=", run([(200, rec("pass"))])[2][0])
        self.assertEqual(f.main(["--sha", SHA, "--repo", REPO, "--phase", "app-debug", "--wait", "0"]), 0)
        with self.assertRaises(SystemExit):
            f.main(["--sha", SHA, "--repo", REPO, "--phase", "release"])

    def test_the_test_compile_phase_names_its_package_set(self):
        clock, urls = Clock(), []

        def fetch(url, timeout):
            urls.append(url)
            clock.t += 5
            return 200, rec("fail", configuration="test-compile")

        word, _ = f.read(SHA, REPO, "12", 600, 300, fetch=fetch, now=clock.now, sleep=clock.sleep,
                         phase="test-compile", packages="CmuxCore,CmuxNext")
        self.assertEqual(word, "fail")
        self.assertIn("phase=test-compile", urls[0])
        self.assertIn("packages=CmuxCore%2CCmuxNext", urls[0])
        # Another phase's record never answers it.
        clock, urls = Clock(), []
        word, _ = f.read(SHA, REPO, "12", 600, 300, fetch=lambda u, t: (200, rec("pass", configuration="debug")),
                         now=clock.now, sleep=clock.sleep, phase="test-compile", packages="A")
        self.assertEqual(word, "none")

    def test_test_compile_read_outlasts_an_unreachable_service(self):
        # cmux#80302 at c77f6946 (2026-12-13 00:07Z): the push run's test-target read got the tunnel's 530 for 60 s,
        # said "none (results service down (HTTP 530))" and ended green with a warning. Nothing reached the
        # controller, so nothing submitted the compile or posted cmux-next/test-compile, and land-judge held the PR
        # on compile_missing. No caller compiles test targets itself on "none", so an unreachable service is retried
        # for the whole --wait: the first read that gets through submits the compile.
        clock, urls = Clock(), []

        def fetch(url, timeout):
            urls.append(url)
            clock.t += 1
            if clock.t < 600:
                return 530, None, None
            return 200, rec("running", configuration="test-compile", status_poster="controller"), None

        word, why = f.read(SHA, REPO, "12", 1500, 600, fetch=fetch, now=clock.now, sleep=clock.sleep,
                           phase="test-compile", packages="CmuxNext", handoff=True)
        self.assertEqual(word, "handed_off", why)
        self.assertGreaterEqual(clock.t, 600)
        # Unreachable for all of --wait is still no verdict, never a pass, and it ends by the deadline.
        clock = Clock()
        word, why = f.read(SHA, REPO, "12", 1500, 600, fetch=lambda u, t: (530, None, None), now=clock.now,
                           sleep=clock.sleep, phase="test-compile", packages="CmuxNext", handoff=True)
        self.assertEqual(word, "none")
        self.assertIn("530", why)
        self.assertLessEqual(clock.t, 1500 + 60)
        # The app compile's read still hands back at once: its callers compile themselves on "none".
        self.assertEqual(run([(530, None, None, 1)])[0], "none")
        self.assertLess(run([(530, None, None, 1)])[3], 100)

    def test_test_compile_without_packages_is_no_verdict(self):
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(f.main(["--sha", SHA, "--repo", REPO, "--phase", "test-compile", "--wait", "0"]), 0)
        self.assertEqual(out.getvalue().strip(), "none")

class WorkflowCallsIt(unittest.TestCase):
    def test_every_stub_call_runs_without_gnu_timeout(self):
        # Mac runners have no GNU timeout: "timeout: command not found" made every stub word "none", so each
        # head compiled twice (2026-11-21 from 18Z). The script bounds its own wait (--wait) and the job has
        # timeout-minutes.
        # The calls left cmux-next.yml for the fast gates and fleet workflows, so every workflow is read.
        wfs = (Path(__file__).resolve().parents[3] / ".github/workflows").glob("*.yml")
        calls = [l for wf in wfs for l in wf.read_text().splitlines() if "scripts/ci/fleet_compile_result.py" in l]
        self.assertTrue(calls)
        for line in calls:
            self.assertNotRegex(line, r"\btimeout\s+\d", line.strip())




class LandTierTest(unittest.TestCase):
    """--tier (app-compile-fleet): an unlabeled pull request head is deferred to land and the job ends at once."""

    def read(self, answers, tier):
        clock, urls = Clock(), []

        def fetch(url, timeout):
            urls.append(url)
            clock.t += 1
            return answers[min(len(urls) - 1, len(answers) - 1)]

        word, why = f.read(SHA, REPO, "12", 2400, 300, fetch=fetch, now=clock.now, sleep=clock.sleep,
                           phase="app-debug", tier=tier)
        return word, why, urls, clock.t

    def test_tier_asks_for_the_land_tier_and_ends_on_awaiting_land_in_one_read(self):
        deferred = rec("awaiting_land", configuration="debug", reason="no ready-to-land or full-ci label")
        word, why, urls, took = self.read([(200, deferred, None)], tier=True)
        self.assertEqual((word, len(urls)), ("awaiting_land", 1))
        self.assertIn("tier=1", urls[0])
        self.assertIn("no ready-to-land", why)
        self.assertLess(took, 5)

    def test_a_labeled_head_is_still_waited_for(self):
        running, done = rec("running", configuration="debug"), rec("pass", configuration="debug")
        self.assertEqual(self.read([(200, running, None), (200, done, None)], tier=True)[0], "pass")

    def test_without_tier_nothing_changes(self):
        word, _why, urls, _took = self.read([(200, rec("pass", configuration="debug"), None)], tier=False)
        self.assertEqual(word, "pass")
        self.assertNotIn("tier=", urls[0])


if __name__ == "__main__":
    unittest.main()
