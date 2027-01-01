#!/usr/bin/env python3
"""A main workflow that checks out feat-cmux-next and signs with the web OTA key also passes its ML-DSA-87 partner.

Schedules run from main, so main carries twins of feat-cmux-next workflows that check out feat-cmux-next and
run its scripts. feat-cmux-next's web-ota-pointer.py refuses to sign a classical-only file once the keys file
names an ML-DSA-87 partner, so a twin that passes SIGNING_KEY without CMUX_PQ_SIGNING_KEY fails each time it
signs: the main twin of cloud-machine-rollout-step.yml failed at 17:13, 17:24 and 17:38Z on 2026-12-09
(run 48364177990), each time it stepped the share, while feat-cmux-next's copy already had the key.
"""

import os
import re
import unittest

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOWS = os.path.join(ROOT, ".github", "workflows")


def feat_checkout_signing_steps():
    for name in sorted(os.listdir(WORKFLOWS)):
        if not name.endswith((".yml", ".yaml")):
            continue
        with open(os.path.join(WORKFLOWS, name), encoding="utf-8") as f:
            doc = yaml.load(f, Loader=yaml.BaseLoader) or {}
        for job_id, job in (doc.get("jobs") or {}).items():
            steps = job.get("steps") or [] if isinstance(job, dict) else []
            checks_out_feat = any(
                isinstance(s, dict) and str(s.get("uses", "")).startswith("actions/checkout@")
                and (s.get("with") or {}).get("ref") == "feat-cmux-next"
                for s in steps
            )
            if not checks_out_feat:
                continue
            for step in steps:
                env = (step or {}).get("env") or {} if isinstance(step, dict) else {}
                if re.search(r"secrets\.CMUX_WEB_OTA_SIGNING_KEY\b", str(env.get("SIGNING_KEY", ""))):
                    yield name, job_id, step.get("name", "?"), env


class MainTwinPassesPqSigningKey(unittest.TestCase):
    def test_feat_checkout_signers_pass_the_pq_partner(self):
        found = list(feat_checkout_signing_steps())
        self.assertTrue(found, "no main workflow signs from a feat-cmux-next checkout; the detector would pass vacuously")
        missing = [
            f"{name}:{job}:{step}" for name, job, step, env in found
            if not re.search(r"secrets\.CMUX_WEB_OTA_PQ_SIGNING_KEY\b", str(env.get("CMUX_PQ_SIGNING_KEY", "")))
        ]
        self.assertEqual(missing, [], "pass CMUX_PQ_SIGNING_KEY: ${{ secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY }}")


class RolloutStepBySchedule(unittest.TestCase):
    def test_the_schedule_steps_only_when_a_variable_asks_for_it(self):
        """Schedules run this copy, so the condition has to be here as well as in feat-cmux-next's."""
        with open(os.path.join(WORKFLOWS, "cloud-machine-rollout-step.yml"), encoding="utf-8") as f:
            condition = yaml.load(f, Loader=yaml.BaseLoader)["jobs"]["step"]["if"]

        def runs(event, **variables):
            text = re.sub(r"vars\.(\w+)", lambda m: repr(variables.get(m[1], "")), condition)
            text = text.replace("github.event_name", repr(event)).replace("github.repository", "'manaflow-ai/cmux'")
            return eval(text.replace("&&", " and ").replace("||", " or "), {"__builtins__": {}})

        self.assertTrue(runs("workflow_dispatch", CLOUD_MACHINE_FIRST_PCT="0"))
        self.assertFalse(runs("schedule", CLOUD_MACHINE_FIRST_PCT="0"))
        self.assertTrue(runs("schedule", CLOUD_MACHINE_FIRST_PCT="0", CLOUD_MACHINE_ROLLOUT_STEP_BY_ITSELF="true"))
        self.assertFalse(runs("workflow_dispatch"))


if __name__ == "__main__":
    unittest.main()
