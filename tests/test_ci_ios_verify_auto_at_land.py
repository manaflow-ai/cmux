"""cmux ios verify (auto) requests a verify once per landing attempt, not on every push (heavy-at-land).

Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period." The request job ran on every
opened and synchronize head of an iOS pull request: in 6 h to 11-29 03Z, 682 heads requested a verify while 130
heads ran the ios fast verdict the proof gates, about 50k runner-min a day. With CI_HEAVY_AT_LAND and
CI_IOS_VERIFY_AT_LAND on (unset is on), only the labeled event that adds ready-to-land or full-ci to a non-draft head
requests one; either at 0 restores every opened and synchronize head, and then no label event requests.
The job `if:` is read with the GitHub expression evaluator of tests/test_ci_edit_events_start_no_runner.py.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_edit_events_start_no_runner as gh  # noqa: E402

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"
DOC = yaml.safe_load(WORKFLOW.read_text())
REQUEST_IF = gh.condition(DOC["jobs"]["request"]["if"])
# The auto verify runs only under the simulator gate (vars.CI_IOS_GATE=sim, scripts/ci/ios_dev_build_gate.py).
LIVE_VARS = {"CI_EVAL_STEP_GATEWAY": "mac-gateway", "CI_IOS_GATE": "sim"}


def requests(action: str, label: str | None = None, draft: bool = False, **variables: str) -> bool:
    event = gh.pr_event(action, "feat-cmux-next")
    event["pull_request"]["draft"] = draft
    if label is not None:
        event["label"] = {"name": label}
    context = gh.github_context("pull_request", event)
    context["vars"] = {**LIVE_VARS, **variables}
    return bool(gh.evaluate(REQUEST_IF, context))


class IosVerifyAutoAtLandTest(unittest.TestCase):
    def test_trigger_listens_to_labeled(self) -> None:
        on = DOC.get("on", DOC.get(True))
        self.assertIn("labeled", on["pull_request"]["types"])

    def test_default_requests_only_at_the_land_handoff(self) -> None:
        self.assertTrue(requests("labeled", "ready-to-land"))
        self.assertTrue(requests("labeled", "full-ci"))
        for action in ("opened", "synchronize"):
            self.assertFalse(requests(action), action)
        self.assertFalse(requests("labeled", "risk:low"))
        self.assertFalse(requests("labeled", "ready-to-land", draft=True))

    def test_either_switch_off_restores_every_head(self) -> None:
        for switch in ("CI_HEAVY_AT_LAND", "CI_IOS_VERIFY_AT_LAND"):
            for action in ("opened", "synchronize"):
                self.assertTrue(requests(action, **{switch: "0"}), (switch, action))
            self.assertFalse(requests("labeled", "ready-to-land", **{switch: "0"}), switch)

    def test_the_existing_off_switches_still_win(self) -> None:
        self.assertFalse(requests("labeled", "ready-to-land", CI_IOS_VERIFY_AUTO="0"))
        self.assertFalse(requests("labeled", "ready-to-land", CI_IOS_VERIFY_PROOF="0"))
        self.assertFalse(requests("labeled", "ready-to-land", CI_EVAL_STEP_GATEWAY=""))


if __name__ == "__main__":
    unittest.main()
