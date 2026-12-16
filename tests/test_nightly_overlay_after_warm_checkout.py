"""Nightly warm checkouts start with the workflow commit and can restore the run's local pin."""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


class NightlyScriptsAfterWarmCheckout(unittest.TestCase):
    def test_warm_checkouts_have_no_remote_overlay_step(self) -> None:
        text = WF.read_text(encoding="utf-8")
        runs = [line for line in text.splitlines()
                if re.match(r"^\s+run: (?:&warm-checkout-run )?bash .*nightly-steps/warm-checkout\.sh\s*$", line)
                or re.match(r"^\s+run: \*warm-checkout-run\s*$", line)]
        self.assertGreaterEqual(len(runs), 2, "warm-checkout.sh steps not found")
        self.assertIsNone(re.search(r"(?m)^\s*-\s*\*ci-infra-scripts\s*$", text))

    def test_pinned_checkout_does_not_overwrite_either_running_script(self) -> None:
        jobs = yaml.safe_load(WF.read_text())["jobs"]
        pinned = ("nightly-next-one", "nightly-next-prebuild", "nightly-next-build", "nightly-next-hedge")
        runs = []
        for job in pinned:
            warm = [s for s in jobs[job]["steps"] if s.get("name", "").startswith("Checkout build ref (")]
            self.assertEqual(len(warm), 1, job)
            runs.append(warm[0]["run"])
        self.assertEqual(len(set(runs)), 1)

        # An overlay can replace both files while bash still has unread input in each.
        with tempfile.TemporaryDirectory() as tmp:
            tools = Path(tmp) / ".publish-tooling/scripts/ci/nightly-steps"
            tools.mkdir(parents=True)
            (tools / "warm-checkout.sh").write_text(
                '[[ ! "$0" -ef .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh ]] || exit 21\n'
                'bash "$(dirname "$0")/relay-infra-overlay.sh" || exit $?\n'
                'echo checkout-finished\n'
            )
            (tools / "relay-infra-overlay.sh").write_text(
                '[[ ! "$0" -ef .publish-tooling/scripts/ci/nightly-steps/relay-infra-overlay.sh ]] || exit 22\n'
                'for f in .publish-tooling/scripts/ci/nightly-steps/*.sh; do echo replacement > "$f"; done\n'
                'echo relay-finished\n'
            )
            result = subprocess.run(
                ["bash", "-e", "-c", runs[0]], cwd=tmp,
                env={"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "CI_INFRA_RUN_REF": "a" * 40},
                capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["relay-finished", "checkout-finished"])
            for name in ("warm-checkout.sh", "relay-infra-overlay.sh"):
                self.assertEqual((tools / name).read_text(), "replacement\n")


if __name__ == "__main__":
    unittest.main()
