#!/usr/bin/env python3
"""A state read that GitHub's rate limit refused is an infra fault: no verdict on the commit, not a red one.

cmux nightly interaction latency run 48800660156 (2026-12-11, job 150037664857): every try of
`nightly_interaction_latency.py fetch-state` got HTTP 403 with the repository token's quota spent, including after a
20 min wait for the reset, and the step exited 1 like a broken commit. NOW filed it as base-red-cause
commit:2f651a192d48, a commit no revert clears. The fleet's lost-worker path (cmux#80682, fleet_step_verdict.py and
the "infra fault: a fleet host lost the step" steps) prints `::error title=infra fault::` and exits 3; this matches it.
A read that failed any other way (a bad archive, a 404) stays exit 1, and a read that worked stays exit 0.
"""
from __future__ import annotations

import contextlib
import email.message
import sys
import io
import os
import tempfile
import unittest
from unittest import mock
import urllib.error

SCRIPT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "nightly_interaction_latency.py")


sys.path.insert(0, os.path.dirname(SCRIPT))
import nightly_interaction_latency  # by name: one module object (tests/test_script_module_loads.py)


def load(test: unittest.TestCase):
    mod = nightly_interaction_latency

    class NoSleep:  # the retry waits (up to 20 min each) pass at once
        @staticmethod
        def sleep(*_a, **_kw):
            return None

    patcher = mock.patch.object(mod, "job_deadline", NoSleep)  # undone after the test: the module is shared
    patcher.start()
    test.addCleanup(patcher.stop)
    return mod


def rate_limited() -> urllib.error.HTTPError:
    headers = email.message.Message()
    headers["X-RateLimit-Remaining"] = "0"
    headers["X-RateLimit-Reset"] = "0"
    return urllib.error.HTTPError("https://api.github.com/x", 403, "Forbidden", headers, None)


def run_fetch_state(mod, fetch) -> tuple[int, str]:
    mod.fetch_state = fetch
    out = io.StringIO()
    with tempfile.TemporaryDirectory() as d, contextlib.redirect_stdout(out):
        code = mod.main(["fetch-state", "--repo", "o/r", "--dir", d])
    return code, out.getvalue()


class StateReadVerdict(unittest.TestCase):
    def test_a_rate_limited_read_is_an_infra_fault_not_a_red(self) -> None:
        mod = load(self)

        def fetch(*_a):
            raise rate_limited()

        code, out = run_fetch_state(mod, fetch)
        self.assertEqual(code, 3, out)
        self.assertIn("::error title=infra fault::", out)
        self.assertIn("rate limit", out)

    def test_a_rate_limit_then_a_bare_403_is_still_the_rate_limit(self) -> None:
        # Run 48800660156's later tries printed only "HTTP Error 403": the quota was still spent.
        mod = load(self)
        errors = [rate_limited(), urllib.error.HTTPError("u", 403, "Forbidden", email.message.Message(), None),
                  urllib.error.HTTPError("u", 403, "Forbidden", email.message.Message(), None)]

        def fetch(*_a):
            raise errors.pop(0)

        code, out = run_fetch_state(mod, fetch)
        self.assertEqual(code, 3, out)

    def test_any_other_failed_read_stays_a_red(self) -> None:
        mod = load(self)

        def fetch(*_a):
            raise ValueError("bad state archive")

        code, out = run_fetch_state(mod, fetch)
        self.assertEqual(code, 1, out)
        self.assertNotIn("infra fault", out)

    def test_a_read_that_worked_is_green(self) -> None:
        mod = load(self)
        self.assertEqual(run_fetch_state(mod, lambda *_a: True)[0], 0)
        self.assertEqual(run_fetch_state(mod, lambda *_a: False)[0], 0)


if __name__ == "__main__":
    unittest.main()
