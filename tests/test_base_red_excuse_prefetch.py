"""base_red_excuse reads a judgement's failed head job logs at once (prefetch_head_logs), not one after another.
cmux#38891 (2026-12-09): 503 check runs, the judgement past its 240 s bound with its time in serial log reads."""
import subprocess
import sys
import threading
import time
import unittest
import unittest.mock
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmux"


class PrefetchHeadLogs(unittest.TestCase):
    def wire(self, calls, lock):
        class Gh:
            def __init__(self, argv, stdout, stderr, **kwargs):
                with lock:
                    calls[tuple(argv)] += 1
                time.sleep(0.3)
                stdout.write(b"log")
                self.returncode = 0

            def wait(self, timeout=None):
                return 0

            def kill(self):
                pass
        return unittest.mock.patch.object(subprocess, "Popen", Gh)

    def test_six_failed_logs_cost_about_one_read_and_none_is_read_twice(self):
        calls: Counter = Counter()
        github = bre.GitHub()
        jobs = [{"id": n, "run_id": 10, "conclusion": "failure"} for n in range(1, 7)]

        @bre.one_judgement
        def judgement():
            bre.prefetch_head_logs(REPO, jobs, github)
            for job in jobs:  # judge's own loop, one after another
                github.log(REPO, job)
        with self.wire(calls, threading.Lock()), unittest.mock.patch.object(bre, "glaeda_log", None):
            started = time.monotonic()
            judgement()
            took = time.monotonic() - started
        self.assertEqual(len(calls), 6, calls)
        self.assertEqual(set(calls.values()), {1}, calls)
        self.assertLess(took, 1.2, f"6 reads of 0.3 s took {took:.2f} s: they ran one after another")

    def test_a_failed_read_is_left_for_the_loop(self):
        github = unittest.mock.Mock()
        github.log.side_effect = RuntimeError("boom")
        jobs = [{"id": n, "conclusion": "failure"} for n in (1, 2)]
        bre.prefetch_head_logs(REPO, jobs, github)  # raises nothing
        self.assertEqual(github.log.call_count, 2)

    def test_green_and_idless_jobs_are_not_read(self):
        github = unittest.mock.Mock()
        bre.prefetch_head_logs(REPO, [{"id": 1, "conclusion": "success"}, {"conclusion": "failure"}], github)
        github.log.assert_not_called()


if __name__ == "__main__":
    unittest.main()
