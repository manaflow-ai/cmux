#!/usr/bin/env python3
"""generate-nightly-deltas checks out only scripts/ of the build ref, and the reel's apt install retries.

republish-nightly-deltas uses a sparse build-ref checkout and reads only scripts/ plus the root .xcode-version
that select-ci-xcode.sh reads (cone mode keeps root files), and .publish-tooling.
generate-nightly-deltas runs on the signer and checks nothing out (RFD 0217, cmux#83643): it downloads this run's
scripts/ci pack and admits it by digest, so every script it runs comes from that admitted pack.

The same run's publish-nightly-reel timed out in "Install ffmpeg" at its 6 min limit on a slow apt mirror
(14:15:28Z), so apt now retries with a per-request timeout under a 10 min step limit.
"""

from pathlib import Path
import re
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
REEL_SCRIPT = ROOT / "scripts/ci/nightly-steps/reel-install-ffmpeg.sh"
CHECKOUT = "Checkout build ref"
OPTIONAL_PIN = ".github/ci-infra.pin"
JOBS = ("republish-nightly-deltas",)
SIGNER_JOB = "generate-nightly-deltas"
# A repo path a run line reads from the build checkout, not from .publish-tooling.
REPO_PATH = re.compile(r"(?<![\w./-])(?:\./)?((?:scripts|\.github)/[\w./-]+)")


def jobs() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]


def checkout(job: str) -> dict:
    return next(s for s in jobs()[job]["steps"] if s.get("name") == CHECKOUT)


class DeltasSparseCheckoutTests(unittest.TestCase):
    def test_signer_job_checks_nothing_out_and_admits_its_scripts_by_digest(self) -> None:
        steps = jobs()[SIGNER_JOB]["steps"]
        self.assertFalse([s for s in steps if str(s.get("uses", "")).startswith("actions/checkout")])
        names = [s.get("name", "") for s in steps]
        admit = next(i for i, n in enumerate(names) if n.startswith("Admit this run's signing scripts by their digest"))
        claim = names.index("Claim the signing slot")
        self.assertLess(admit, claim)

    def test_build_ref_checkout_is_sparse(self) -> None:
        for job in JOBS:
            with self.subTest(job=job):
                step = checkout(job)["with"]
                self.assertEqual(step.get("filter"), "blob:none")
                self.assertEqual(step.get("sparse-checkout", "").split(), ["scripts"])
                # Cone mode keeps the root files, and select-ci-xcode.sh reads .xcode-version.
                self.assertNotIn("sparse-checkout-cone-mode", step)

    def test_every_path_the_job_reads_is_checked_out(self) -> None:
        for job in JOBS:
            sparse = checkout(job)["with"]["sparse-checkout"].split()
            for step in jobs()[job]["steps"]:
                commands = "\n".join(line for line in step.get("run", "").splitlines()
                                     if not line.lstrip().startswith("#"))
                for path in REPO_PATH.findall(commands):
                    if path == OPTIONAL_PIN and '[ -f "$pin" ] ||' in commands:
                        continue  # the shared ci-infra overlay step skips itself when the pin is not checked out
                    with self.subTest(job=job, step=step.get("name"), path=path):
                        self.assertTrue(any(path.startswith(f"{d}/") for d in sparse), path)
                        self.assertTrue((ROOT / path).exists(), path)


class ReelFfmpegInstallTests(unittest.TestCase):
    def test_apt_retries_inside_a_longer_step_limit(self) -> None:
        step = next(s for s in jobs()["publish-nightly-reel"]["steps"] if s.get("name") == "Install ffmpeg")
        self.assertGreaterEqual(step["timeout-minutes"], 10)
        script = REEL_SCRIPT.read_text()
        for command in ("apt-get update", "apt-get install"):
            line = next(l for l in script.splitlines() if command in l)
            self.assertIn("Acquire::Retries=", line)
            self.assertIn("Acquire::http::Timeout=", line)


if __name__ == "__main__":
    unittest.main()
