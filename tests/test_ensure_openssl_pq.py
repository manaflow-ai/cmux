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

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
NEEDS = re.compile(
    r"(?<![\w-])(?:web-ota-pointer\.py|web-pieces-file\.py|web-pieces-publish\.sh"
    r"|cmux-machine-channel\.py|cmux-machine-channel-point\.sh|cmux-linux-release-aliases\.sh"
    r"|cmux-linux-nightly-follow\.sh|linux-release-sign\.sh"
    r"|cmux-config-ring\.py|cmux-patch-bundle\.py"
    r"|checks-web-update-pointer\.sh|cmux-tui-point-channel\.sh|cmux_tui_channel_keeper\.py"
    r"|release-notes-sign\.sh)"
)
PQ_SECRET_REF = re.compile(r"(?:CMUX_PQ_SIGNING_KEY|CMUX_WEB_OTA_PQ_SIGNING_KEY|CONTENT_SIGNING_PQ_PEM)")
ENSURE = "scripts/ci/ensure-openssl-pq.sh"


def _step_needs_openssl_pq(step):
    if not isinstance(step, dict):
        return False
    run_lines = [
        line for line in str(step.get("run", "")).splitlines()
        if not line.lstrip().startswith("#")
    ]
    if NEEDS.search("\n".join(run_lines)):
        return True
    env = step.get("env")
    if isinstance(env, dict):
        for k, v in env.items():
            if PQ_SECRET_REF.search(str(k)) or PQ_SECRET_REF.search(str(v)):
                return True
    return False


def jobs_missing_the_step(root=ROOT):
    missing = []
    for path in sorted(glob.glob(os.path.join(root, ".github/workflows/*.yml"))):
        with open(path) as handle:
            doc = _safe_load_yaml(handle) or {}
        for name, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            steps = job.get("steps") or []
            first_need = next((i for i, step in enumerate(steps) if _step_needs_openssl_pq(step)), None)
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
        with open(os.path.join(ROOT, ENSURE)) as handle:
            text = handle.read()
        self.assertRegex(text, r"\nOPENSSL_VERSION=3\.(5|[6-9])\.\d+\n")
        self.assertRegex(text, r"\nOPENSSL_SHA256=[0-9a-f]{64}\n")


if __name__ == "__main__":
    unittest.main()
