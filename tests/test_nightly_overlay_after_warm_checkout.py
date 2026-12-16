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

        # Only the checkout is a stand-in. The real relay should replace both
        # scripts in the source tree without overwriting either running file.
        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp)
            tools = ws / ".publish-tooling/scripts/ci/nightly-steps"
            tools.mkdir(parents=True)
            ci = ws / "scripts/ci"
            steps = ci / "nightly-steps"
            steps.mkdir(parents=True)
            env = {"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "GITHUB_WORKSPACE": tmp,
                   "GLAEDA_GIT_MIRROR_DIR": str(ws / "empty"), "HOME": tmp}

            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "-c", "user.name=test", "-c", "user.email=test@example.org", *args],
                    cwd=ws, env=env, check=True, capture_output=True, text=True, timeout=15,
                    stdin=subprocess.DEVNULL,
                ).stdout.strip()

            names = ("warm-checkout.sh", "relay-infra-overlay.sh")
            for name in names:
                (steps / name).write_text("exit 23\n")
            git("init", "-q")
            git("add", "scripts")
            git("commit", "-qm", "pinned scripts")
            pin = git("rev-parse", "HEAD")
            (tools / names[0]).write_text(
                '[[ ! "$0" -ef .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh ]] || exit 21\n'
                'bash "$(dirname "$0")/relay-infra-overlay.sh" || exit $?\n'
                'echo checkout-finished\n'
            )
            relay = WF.parents[2] / "scripts/ci/nightly-steps/relay-infra-overlay.sh"
            (tools / names[1]).write_bytes(relay.read_bytes())
            for name in names:
                (steps / name).write_text("exit 24\n")

            for ref in ("invalid", "a" * 40, pin):
                with self.subTest(ref=ref):
                    result = subprocess.run(
                        ["bash", "-e", "-c", runs[0]], cwd=ws, env={**env, "CI_INFRA_RUN_REF": ref},
                        capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("checkout-finished", result.stdout)
                    if ref == pin:
                        self.assertIn("overlaid 2 scripts/ci dir(s)", result.stdout)
                        for directory in (tools, steps):
                            for name in names:
                                self.assertEqual((directory / name).read_text(), "exit 23\n")
                    else:
                        self.assertIn("::warning title=infra overlay lost::", result.stdout)
                        self.assertEqual((tools / names[1]).read_bytes(), relay.read_bytes())
                        for name in names:
                            self.assertEqual((steps / name).read_text(), "exit 24\n")


if __name__ == "__main__":
    unittest.main()
