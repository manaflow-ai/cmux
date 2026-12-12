#!/usr/bin/env python3
"""ci-infra-overlay's fetch job names an environment.

Every dispatchable caller passes CI_INFRA_READ_TOKEN to the reusable fetch, and a called job that reads a passed secret
names an environment (tests/test_supplychain_security.py). Base 4180405c: acpmux-sim-sweep.yml and 213 more callers
failed it, because the fetch job named none. ci-routing-agent has no branch policy, so pull requests and forks still
run it; deployment: false records no deployment per run. The fetch still fails closed (its own steps, unchanged)."""
import unittest
from pathlib import Path

import yaml

FETCH = Path(__file__).resolve().parent.parent / ".github/workflows/ci-infra-overlay.yml"


class FetchEnvironment(unittest.TestCase):
    def test_the_fetch_job_names_an_environment(self) -> None:
        fetch = yaml.safe_load(FETCH.read_text())["jobs"]["fetch"]
        self.assertEqual(fetch.get("environment"), {"name": "ci-routing-agent", "deployment": False},
                         fetch.get("environment"))


if __name__ == "__main__":
    unittest.main()
