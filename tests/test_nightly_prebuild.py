"""nightly_prebuild.py: the gate, the bounded take wait and its fallbacks (no network, no real clock)."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import nightly_prebuild as pb  # noqa: E402

REPO, RUN = "o/r", "7"


def fetcher(jobs=(), artifact=False, fail=False):
    def fetch(path):
        if fail:
            raise OSError("down")
        if "/artifacts" in path:
            return {"artifacts": [{"name": pb.artifact_name(RUN), "expired": False}] if artifact else []}
        return {"jobs": list(jobs)}
    return fetch


def job(name, status, conclusion=None, steps=()):
    return {"name": name, "status": status, "conclusion": conclusion, "steps": list(steps)}


class Gate(unittest.TestCase):
    def test_go_while_consumer_has_not_taken(self):
        running = job(pb.CONSUMER_JOB, "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "in_progress"}])
        self.assertEqual(pb.gate(fetcher([running]), REPO, RUN), "go")

    def test_skip_after_take_step(self):
        done = job(pb.CONSUMER_JOB, "in_progress", steps=[{"name": pb.TAKE_STEP, "status": "completed"}])
        self.assertEqual(pb.gate(fetcher([done]), REPO, RUN), "skip")

    def test_skip_when_consumer_finished(self):
        self.assertEqual(pb.gate(fetcher([job(pb.CONSUMER_JOB, "completed", "success")]), REPO, RUN), "skip")

    def test_go_when_api_down(self):
        self.assertEqual(pb.gate(fetcher(fail=True), REPO, RUN), "go")


class Take(unittest.TestCase):
    def run_take(self, fetch):
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds
        return pb.take_wait(fetch, REPO, RUN, sleep=sleep, clock=lambda: now[0])

    def test_ready_when_archive_exists(self):
        self.assertEqual(self.run_take(fetcher(artifact=True))[0], "ready")

    def test_compile_without_prebuild_job(self):
        self.assertEqual(self.run_take(fetcher())[0], "compile")

    def test_compile_when_guest_never_starts(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "queued")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("had not started", why)

    def test_compile_when_prebuild_hangs(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "in_progress")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("did not finish", why)

    def test_compile_when_prebuild_failed(self):
        verdict, why = self.run_take(fetcher([job(pb.PREBUILD_JOB, "completed", "failure")]))
        self.assertEqual(verdict, "compile")
        self.assertIn("failure", why)

    def test_compile_when_api_down(self):
        self.assertEqual(self.run_take(fetcher(fail=True))[0], "compile")

    def test_wait_is_bounded(self):
        self.assertLessEqual(pb.RUN_WAIT_SECONDS, 30 * 60)


if __name__ == "__main__":
    unittest.main()
