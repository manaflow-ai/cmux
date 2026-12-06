#!/usr/bin/env python3
"""cmux reads the RFD 0185 need vocabulary wherever it reads an owned Mac label.

Leo, 2026-12-06: "Stop having the Glaeda labels; we're retiring them in favour of better easier ones". cmuxterm-hq
RFD 0185 section 5 replaces the glaeda-* and mac-* labels with need words: a Mac job asks `cmux-mac`, one size word
(`cmux-s`, `cmux-m`, ...) and capability words (`cmux-gui`, `cmux-sim`, `cmux-sign`, ...), as a JSON array. This
step is the reading half: a variable may hold a need class and every reader takes it as an owned Mac, so each
variable can move to the words once runners carry them. Nothing here changes a route on its own: a job asking bare
`cmux-mac` (the controller's grants, the launch smoke's `cmux-gui-ready` ask) is no need class and keeps its route.

This test fails when:
- pr_runner_pool.need_class() takes labels that are not exactly one platform, one size and known capability words;
- the rescue or the janitor stops keying a need-class job as its own owned queue, or starts keying a bare cmux-mac
  job as one;
- the policy refuses a need class a variable may hold, or accepts one a runner could not carry or that puts a trust
  word on a pull request lane;
- an owned-Mac bound in a workflow (`startsWith(X, 'glaeda-') || startsWith(X, 'mac-')`) leaves out `cmux-mac`,
  or a nightly-slot runs-on stops taking a need class that asks cmux-sign.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import owned_pool_rescue  # noqa: E402
import pr_runner_pool  # noqa: E402
import queue_janitor  # noqa: E402
import runner_label_policy as policy  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
OWNED_BOUND = re.compile(r"startsWith\(([^,()]+), 'glaeda-'\) \|\| startsWith\(\1, 'mac-'\)( \|\| startsWith\(\1, 'cmux-mac'\))?")


class NeedClassTests(unittest.TestCase):
    def test_need_class_keys_platform_size_and_capabilities(self) -> None:
        self.assertEqual(pr_runner_pool.need_class(["cmux-mac", "cmux-s"]), "cmux-mac+cmux-s")
        self.assertEqual(pr_runner_pool.need_class(["self-hosted", "cmux-gui", "cmux-mac", "cmux-s"]),
                         "cmux-mac+cmux-gui+cmux-s")

    def test_need_class_refuses_anything_else(self) -> None:
        for labels in (["cmux-mac"], ["cmux-mac", "cmux-gui-ready"], ["cmux-mac", "xcode-26.6"],
                       ["cmux-mac", "cmux-s", "cmux-m"], ["cmux-s"], ["cmux-mac", "cmux-s", "glaeda-ram-48"],
                       ["cmux-mac", "cmux-s", "cmux-s"], ["mac-std"], []):
            self.assertEqual(pr_runner_pool.need_class(labels), "", labels)

    def test_rescue_and_janitor_key_a_need_class_job(self) -> None:
        job = {"name": "build", "labels": ["cmux-mac", "cmux-s"]}
        self.assertEqual(owned_pool_rescue.job_pool(job), "cmux-mac+cmux-s")
        self.assertTrue(owned_pool_rescue.owned_mac_label("cmux-mac+cmux-s"))
        self.assertEqual(queue_janitor.lane_label(job), "cmux-mac+cmux-s")
        self.assertIn("names no Xcode", owned_pool_rescue.owned_compatible("cmux-mac+cmux-s", "glaeda-std-xcode-26.6"))

    def test_a_bare_cmux_mac_job_keeps_its_route(self) -> None:
        for labels in (["cmux-mac"], ["cmux-mac", "cmux-gui-ready"], ["cmux-mac", "xcode-26.6"]):
            job = {"name": "smoke", "labels": labels}
            self.assertIsNone(owned_pool_rescue.job_pool(job), labels)
            self.assertIsNone(queue_janitor.lane_label(job), labels)


class PolicyTests(unittest.TestCase):
    def test_nightly_slot_takes_a_need_class_asking_sign(self) -> None:
        self.assertIsNone(policy.nightly_slot_reason('["cmux-mac","cmux-m","cmux-sign"]'))
        self.assertIsNone(policy.nightly_slot_reason("glaeda-nightly-std-xcode-26.6"))
        self.assertIn("cmux-sign", policy.nightly_slot_reason('["cmux-mac","cmux-m"]'))
        self.assertIn("size word", policy.nightly_slot_reason('["cmux-mac","cmux-sign"]'))
        self.assertIn("need word", policy.nightly_slot_reason('["cmux-mac","cmux-s","cmux-sign","glaeda-ram-48"]'))

    def test_side_lane_labels_take_a_shared_need_class(self) -> None:
        self.assertIsNone(policy.side_lane_labels_reason('["cmux-mac","cmux-s"]'))
        self.assertIsNone(policy.side_lane_labels_reason('["cmux-mac","cmux-m","cmux-gui"]'))
        self.assertIn("trust word", policy.side_lane_labels_reason('["cmux-mac","cmux-s","cmux-secret"]'))
        self.assertIn("twice", policy.side_lane_labels_reason('["cmux-mac","cmux-s","cmux-s"]'))

    def test_the_variable_report_takes_need_classes(self) -> None:
        self.assertEqual(policy.drifted_runner_variables({
            "CI_NIGHTLY_NEXT_BUILD_RUNNER": '["cmux-mac","cmux-m","cmux-sign"]',
            "CI_SIDE_LANE_LABELS": '["cmux-mac","cmux-s"]',
            "CI_SIDE_LANE_RUNNER": "cmux-mac",
            "MACOS_RUNNER_PR": "cmux-mac",
        }), [])


class WorkflowTests(unittest.TestCase):
    def test_every_owned_mac_bound_takes_cmux_mac(self) -> None:
        missing = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            for number, line in enumerate(path.read_text().splitlines(), 1):
                for match in OWNED_BOUND.finditer(line):
                    if not match.group(2):
                        missing.append(f"{path.name}:{number}: {match.group(0)}")
        self.assertEqual(missing, [], "an owned-Mac bound leaves out cmux-mac")

    def test_nightly_slot_runs_on_takes_a_need_class(self) -> None:
        for name in ("nightly-next-canary.yml", "nightly-next-launch-smoke.yml"):
            text = (WORKFLOWS / name).read_text()
            self.assertIn("startsWith(vars.CI_NIGHTLY_NEXT_BUILD_RUNNER, '[\"cmux-mac\"') && "
                          "contains(vars.CI_NIGHTLY_NEXT_BUILD_RUNNER, '\"cmux-sign\"') && "
                          "fromJSON(vars.CI_NIGHTLY_NEXT_BUILD_RUNNER)", text, name)


if __name__ == "__main__":
    unittest.main()
