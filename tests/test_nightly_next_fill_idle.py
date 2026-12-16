"""scripts/ci/nightly_next_fill_idle.py: start a parallel nightly-next candidate only into an idle slot."""
import datetime as dt
import importlib.util
import pathlib
import unittest

PATH = pathlib.Path(__file__).resolve().parents[1] / "scripts/ci/nightly_next_fill_idle.py"
spec = importlib.util.spec_from_file_location("nightly_next_fill_idle", PATH)
fill = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fill)

NOW = dt.datetime(2026, 12, 7, 4, 0, tzinfo=dt.timezone.utc)
HEAD = "a" * 40


def run(rid, sha=HEAD, status="in_progress", conclusion=None, minutes_ago=30, event="workflow_dispatch", title="Retry nightly-next (2 of 2)"):
    created = (NOW - dt.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {"id": rid, "head_sha": sha, "status": status, "conclusion": conclusion, "created_at": created, "event": event,
            "display_title": title}


def no_jobs(_):
    return []


class FillIdleTest(unittest.TestCase):
    def decide(self, runs, jobs=no_jobs, slots=3, cap=4, spacing=5):
        return fill.decide(HEAD, runs, jobs, slots, cap, spacing, NOW)

    def test_one_open_run_of_three_slots_starts_a_candidate(self):
        go, why = self.decide([run(1)])
        self.assertTrue(go, why)

    def test_a_run_of_the_head_younger_than_15_min_starts_no_second_one(self):
        # Leo, 2026-12-08: "id rather we just deduplicate by like 15 minutes". 48042129390 of 3fc62c3a got two
        # more runs at 11:05Z and 11:15Z.
        go, why = self.decide([run(1, event="push", minutes_ago=14)])
        self.assertFalse(go)
        self.assertIn("dedupe 15", why)

    def test_after_15_min_a_parallel_run_is_allowed_again(self):
        go, why = self.decide([run(1, event="push", minutes_ago=16)])
        self.assertTrue(go, why)

    def test_a_young_run_of_another_commit_does_not_hold_the_head(self):
        go, why = self.decide([run(1, minutes_ago=30), run(2, sha="b" * 40, minutes_ago=6)])
        self.assertTrue(go, why)

    def test_a_run_of_the_head_that_is_notarizing_starts_no_candidate(self):
        # Leo, 2026-12-08: "OVERLAP NOW". 48042129390 of 3fc62c3a was notarizing when two more runs of it started.
        def jobs(run_id, step_status="in_progress"):
            return [{"name": "nightly-next-one", "status": "in_progress",
                     "steps": [{"name": "Notarize app ticket through final DMG", "status": step_status}]}] if run_id == 1 else []
        go, why = self.decide([run(1, event="push", minutes_ago=25)], jobs=jobs)
        self.assertFalse(go)
        self.assertIn("is notarizing", why)
        go, why = self.decide([run(1, event="push", minutes_ago=25)], jobs=lambda rid: jobs(rid, "queued"))
        self.assertTrue(go, why)
        go, why = self.decide([run(1, event="push", minutes_ago=25, status="completed", conclusion="failure")], jobs=jobs)
        self.assertTrue(go, why)

    def test_full_slots_start_nothing(self):
        go, _ = self.decide([run(1), run(2, sha="b" * 40), run(3)])
        self.assertFalse(go)

    def test_one_slot_starts_nothing(self):
        go, _ = self.decide([], slots=1)
        self.assertFalse(go)

    def test_head_at_its_cap_starts_nothing(self):
        runs = [run(i, status="completed", conclusion="failure") for i in range(4)]
        go, why = self.decide(runs)
        self.assertFalse(go)
        self.assertIn("cap", why)

    def test_a_young_start_waits_for_the_spacing(self):
        go, why = self.decide([run(1, sha="b" * 40, minutes_ago=2)])
        self.assertFalse(go)
        self.assertIn("spacing", why)

    def test_a_published_head_starts_nothing(self):
        runs = [run(9, status="completed", conclusion="success")]
        go, why = self.decide(runs, jobs=lambda _: [{"name": "published-build", "conclusion": "success"}])
        self.assertFalse(go)
        self.assertIn("published", why)

    def test_a_run_that_left_its_slot_is_not_a_publication(self):
        runs = [run(9, status="completed", conclusion="success")]
        go, why = self.decide(runs, jobs=lambda _: [{"name": "nightly-next-one", "conclusion": "success"},
                                                     {"name": "published-build", "conclusion": "skipped"}])
        self.assertTrue(go, why)

    def test_a_publishing_run_still_in_its_tail_counts_as_published(self):
        # 2026-12-07: run 47743911544 published 3b0be01 and was still running; the fill started a repeat of it.
        runs = [run(9, minutes_ago=150), run(10, status="completed", conclusion="success", minutes_ago=25,
                                              title="Finish a published nightly-next build (release, deltas, notes, PR comments)")]
        go, why = self.decide(runs)
        self.assertFalse(go)
        self.assertIn("published", why)

    def test_a_red_tail_after_publishing_still_counts_as_published(self):
        runs = [run(9, status="completed", conclusion="failure")]
        go, why = self.decide(runs, jobs=lambda _: [{"name": "published-build", "conclusion": "success"}])
        self.assertFalse(go)
        self.assertIn("published", why)

    def test_a_finish_dispatch_holds_no_slot(self):
        finish = "Finish a published nightly-next build (release, deltas, notes, PR comments)"
        runs = [run(1, sha="b" * 40), run(2, sha="c" * 40, title=finish), run(3, sha="d" * 40, title=finish)]
        go, why = self.decide(runs)
        self.assertTrue(go, why)

    def test_schedule_and_other_events_are_not_loop_runs(self):
        go, why = self.decide([run(1, event="schedule"), run(2, event="schedule"), run(3, event="schedule")])
        self.assertTrue(go, why)


if __name__ == "__main__":
    unittest.main()
