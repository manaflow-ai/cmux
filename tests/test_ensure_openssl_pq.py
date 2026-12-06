#!/usr/bin/env python3
"""Every CI job that signs or checks a signed update envelope gets an OpenSSL with ML-DSA-87 first.

scripts/cmux-next/web-ota-pointer.py (and the scripts that call it) refuses to make or check the ML-DSA-87
signature of an envelope with an OpenSSL before 3.5, and Ubuntu 24.04 ships 3.0. Once web-update-keys.json
names an ML-DSA-87 partner, a job that runs one of them without scripts/ci/ensure-openssl-pq.sh first fails,
so each such job runs that script in a step before the first one that needs it.
"""
import glob
import os
import re
import unittest

import yaml

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
NEEDS = re.compile(
    r"(?<![\w-])(?:web-ota-pointer\.py|cmux-machine-channel\.py|cmux-config-ring\.py|cmux-patch-bundle\.py"
    r"|checks-web-update-pointer\.sh|cmux-tui-point-channel\.sh|cmux_tui_channel_keeper\.py"
    r"|release-notes-sign\.sh)"
)
ENSURE = "scripts/ci/ensure-openssl-pq.sh"


def jobs_missing_the_step(root=ROOT):
    missing = []
    for path in sorted(glob.glob(os.path.join(root, ".github/workflows/*.yml"))):
        with open(path) as handle:
            doc = yaml.safe_load(handle) or {}
        for name, job in (doc.get("jobs") or {}).items():
            steps = job.get("steps") or []
            first_need = next((i for i, step in enumerate(steps) if NEEDS.search(str(step.get("run", "")))), None)
            if first_need is None:
                continue
            if not any(ENSURE in str(step.get("run", "")) for step in steps[:first_need]):
                missing.append(f"{os.path.basename(path)} {name}")
    return missing


class EnsureOpensslPqTest(unittest.TestCase):
    def test_every_envelope_job_gets_openssl_with_ml_dsa_first(self):
        self.assertEqual(jobs_missing_the_step(), [],
                         f"run {ENSURE} in a step before the first that signs or checks an envelope")

    def test_the_script_pins_a_release_by_sha256(self):
        text = open(os.path.join(ROOT, ENSURE)).read()
        self.assertRegex(text, r"\nOPENSSL_VERSION=3\.(5|[6-9])\.\d+\n")
        self.assertRegex(text, r"\nOPENSSL_SHA256=[0-9a-f]{64}\n")


if __name__ == "__main__":
    unittest.main()
