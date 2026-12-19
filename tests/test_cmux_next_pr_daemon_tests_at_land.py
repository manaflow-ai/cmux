"""A ready-to-land feat-cmux-next head whose route reached the daemon tier runs the daemon-test job on the pull
request, not only in the push run (daemon defaults broke the base job five times: cmux#56679, #57557, #54418,
#55157, #49712)."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next.yml"
CLASSIFY = ROOT / "scripts/ci/cmux-next-steps/classify-pull-request-paths.sh"


def land_block() -> str:
    text = CLASSIFY.read_text(encoding="utf-8")
    return text[text.index('if [[ "$EVENT_NAME" == pull_request && "${PR_BASE_REF:-}" == feat-cmux-next && ",$labels," == *,ready-to-land,* \\\n  && "${route_daemon:-}"'):]


class DaemonTestsAtLandTest(unittest.TestCase):
    def run_block(self, labels: str, route_daemon: str, base: str = "feat-cmux-next") -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            out, summary = Path(tmp, "out"), Path(tmp, "summary")
            out.touch()
            script = "set -euo pipefail\nlabels=%s\nroute_daemon=%s\n%s" % (repr(labels), route_daemon, land_block())
            env = {"PATH": os.environ["PATH"], "EVENT_NAME": "pull_request", "PR_BASE_REF": base,
                   "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(summary)}
            subprocess.run(["bash", "-c", script], check=True, env=env, capture_output=True)
            return dict(l.split("=", 1) for l in out.read_text().splitlines() if "=" in l)

    def test_land_head_that_reached_the_daemon_tier_runs_it(self) -> None:
        got = self.run_block("ready-to-land", "true")
        self.assertEqual((got.get("daemon"), got.get("daemon_land")), ("true", "true"))

    def test_other_heads_stay_deferred(self) -> None:
        self.assertEqual(self.run_block("risk:normal", "true"), {})
        self.assertEqual(self.run_block("ready-to-land", "false"), {})
        self.assertEqual(self.run_block("ready-to-land", "true", base="main"), {})

    def test_job_reads_daemon_land_on_feat_cmux_next(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        self.assertEqual(jobs["path_route"]["outputs"]["daemon_land"], "${{ steps.route.outputs.daemon_land }}")
        self.assertIn("needs.path_route.outputs.daemon_land == 'true'", jobs["daemon-test"]["if"])


if __name__ == "__main__":
    unittest.main()
