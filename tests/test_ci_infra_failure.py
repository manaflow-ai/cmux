#!/usr/bin/env python3
"""infra_failure.py names the infra failures a step may run once more, never a real one; ci_steps.run_step retries
them once, within INFRA_RETRY_MAX a job. Goal ci-false-reds-under-half-pct."""
from __future__ import annotations

import io
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ci_steps  # noqa: E402
import infra_failure  # noqa: E402

# One line of a real false red per retryable pattern (rolling 24 h to 2026-11-30 12Z).
INFRA_LINES = {
    "oom-kill": "error: the compiler was killed (SIGKILL): the runner ran out of memory",
    "github-5xx": "gh: HTTP 502: Bad Gateway (https://api.github.com/repos/manaflow-ai/cmux/pulls/1)",
    "network": "fatal: unable to access 'https://github.com/x/y/': Could not resolve host: github.com",
    "cache-io": "error: EIO: failed copying files from cache to destination for package react",
    "git-lock": "fatal: Unable to create '/w/.git/index.lock': File exists.",
    "fleet-unreachable": "cmux-ci: the build controller did not answer",
}
NO_RETRY_LINES = {
    "runner-lost": "The self-hosted runner lost communication with the server.",
    "github-rate-limit": "gh_http: POST /statuses HTTP 403; gave up after 4 tries; rate-limited until 14:05Z",
    "disk-full": "write /tmp/x: No space left on device",
}
REAL = [
    "src/main.rs:1:1: error: expected one of\nCould not resolve host: github.com",
    "error[E0425]: cannot find value `x` in this scope\n  --> src/lib.rs:3:5\nConnection reset by peer",
    "test tests::parses ... FAILED\nfailures:\nHTTP 502: Bad Gateway",
    "FAIL: test_post (tests.test_x.T)\nAssertionError: 1 != 2",
]


class ClassifyTest(unittest.TestCase):
    def test_each_infra_line_retries(self) -> None:
        for name, line in INFRA_LINES.items():
            p = infra_failure.retryable(line)
            self.assertIsNotNone(p, name)
            self.assertEqual(p.name, name)

    def test_no_retry_patterns_classify_but_do_not_retry(self) -> None:
        for name, line in NO_RETRY_LINES.items():
            self.assertEqual(infra_failure.classify(line).name, name)
            self.assertIsNone(infra_failure.retryable(line), name)

    def test_real_failure_vetoes(self) -> None:
        for text in REAL:
            self.assertIsNone(infra_failure.classify(text), text)

    def test_simulator_failures_veto_service_retry(self) -> None:
        # Job 155286751479 prints xcresult summaries without Swift Testing's issue prefix.
        service = INFRA_LINES["github-5xx"]
        for failure in (
            "iOS simulator test cases: Failed 3, Passed 5154, Skipped 43",
            "FAILED: CmuxMobileKit-Package / CmuxMobileWorkspacesTests / QuickSlideStillPaceTests / example()",
        ):
            for output in (service + "\n" + failure, failure + "\n" + service):
                with self.subTest(output=output):
                    self.assertIsNone(infra_failure.retryable(output))
        clean = "iOS simulator test cases: Failed 0, Passed 5154, Skipped 43"
        self.assertIsNotNone(infra_failure.retryable(clean + "\n" + service))

    def test_plain_failure_is_not_infra(self) -> None:
        self.assertIsNone(infra_failure.classify("exit 1\nsomething went wrong"))

    def test_shell_retries_once(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            mark = Path(d) / "ran"
            script = Path(d) / "s.sh"
            script.write_text(f'if [ ! -e {mark} ]; then touch {mark}; echo "Connection reset by peer"; exit 1; fi\n'
                              'echo ok\n')
            out = io.StringIO()
            self.assertEqual(infra_failure.shell(str(script), pause=0, out=out), 0)
            self.assertIn("passed on the second try", out.getvalue())


class RunStepTest(unittest.TestCase):
    def setUp(self) -> None:
        self.p = [mock.patch.object(ci_steps, "INFRA_RETRY_PAUSE_S", 0), mock.patch.object(ci_steps, "_infra_retries", [0])]
        for p in self.p:
            p.start()

    def tearDown(self) -> None:
        for p in self.p:
            p.stop()

    def step(self, d: str, first: str) -> ci_steps.Step:
        mark = Path(d) / "ran"
        return ci_steps.Step(name="s", job="linux", timeout=30,
                             run=f'if [ ! -e {mark} ]; then touch {mark}; echo "{first}"; exit 1; fi; echo ok')

    def test_infra_exit_runs_again(self) -> None:
        with tempfile.TemporaryDirectory() as d, redirect_stdout(io.StringIO()) as out:
            r = ci_steps.run_step(self.step(d, "Could not resolve host: github.com"))
        self.assertEqual(r.code, 0)
        self.assertIn("[infra retry: network]", r.output)
        self.assertIn("Infra retry", out.getvalue())

    def test_real_failure_not_retried(self) -> None:
        with tempfile.TemporaryDirectory() as d, redirect_stdout(io.StringIO()):
            r = ci_steps.run_step(self.step(d, "FAIL: test_x (t.T)"))
        self.assertEqual(r.code, 1)

    def test_cap(self) -> None:
        with mock.patch.object(ci_steps, "INFRA_RETRY_MAX", 0), tempfile.TemporaryDirectory() as d, \
                redirect_stdout(io.StringIO()):
            r = ci_steps.run_step(self.step(d, "Could not resolve host: github.com"))
        self.assertEqual(r.code, 1)


if __name__ == "__main__":
    unittest.main()
