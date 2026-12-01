#!/usr/bin/env python3
"""A step the live controller refuses only for `slim` (`invalid ci-step: ... got "slim"`: its ci-step check is older
than the head's simulator script) is sent once more without `slim`, under its own key, instead of failing the whole
proof with nothing run (2026-11-29, cmux#63286). Any other failure, or a step without `slim`, is not resent."""
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402

HEAD = "a" * 40
REFUSED = ('cmux-ci: controller HTTP 400: invalid ci-step: script scripts/ci/cmux-next-ios-sim.sh test takes '
           'only=TARGET/SUITE,..., ui=SUITE,..., video, profile, got "slim"')


def run(step, answers):
    sent = []

    def dispatch(s, head, pr, strict, attempt="1", queue_s=None, detach=False):
        sent.append((list(s["args"]), attempt))
        return answers[len(sent) - 1]
    with mock.patch.object(ios_verify, "dispatch_step", dispatch):
        return ios_verify.run_step(dict(step), HEAD, 1, False), sent


class SlimRefused(unittest.TestCase):
    def test_refused_slim_is_resent_without_it(self):
        step = {"name": "sim 1/1", "mode": "test", "worker": None, "args": ["test", "ui=X", "video", "slim"]}
        out, sent = run(step, [{"result": "fail", "tail": REFUSED}, {"result": "pass", "tail": ""}])
        self.assertEqual(out["result"], "pass")
        self.assertEqual(sent, [(["test", "ui=X", "video", "slim"], "1"), (["test", "ui=X", "video"], "1-noslim")])

    def test_other_failure_is_not_resent(self):
        step = {"name": "sim 1/1", "mode": "test", "worker": None, "args": ["test", "video", "slim"]}
        out, sent = run(step, [{"result": "fail", "tail": "XCTest failed"}])
        self.assertEqual((out["result"], len(sent)), ("fail", 1))

    def test_step_without_slim_is_not_resent(self):
        step = {"name": "sim 1/1", "mode": "test", "worker": None, "args": ["test", "video"]}
        out, sent = run(step, [{"result": "fail", "tail": REFUSED}])
        self.assertEqual((out["result"], len(sent)), ("fail", 1))


if __name__ == "__main__":
    unittest.main()
