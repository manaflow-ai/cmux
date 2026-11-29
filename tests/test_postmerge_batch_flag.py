"""CI_POSTMERGE_BATCH: the feat-cmux-next push's heavy jobs batch per window only when the repo variable is 'on'.

cmuxterm-hq RFD 0200's post-merge row (hq#40428). Off (unset or any value but 'on'), the gate job is skipped, its
output is empty, and push-head-preflight and the machine channel's plan answer exactly as before.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows"
FLAG_ON = "vars.CI_POSTMERGE_BATCH == 'on'"


def jobs(name: str) -> dict:
    return yaml.load((WF / name).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]


class Gate(unittest.TestCase):
    def check_gate(self, name: str, key: str) -> dict:
        j = jobs(name)
        gate = j["postmerge-batch"]
        self.assertEqual(gate["uses"], "./.github/workflows/base-coalesce.yml")
        self.assertTrue(gate["if"].startswith("${{ " + FLAG_ON + " && github.event_name == 'push' && "
                                              "github.ref == 'refs/heads/feat-cmux-next'"), gate["if"])
        self.assertEqual(gate["with"]["key"], key)
        self.assertNotIn("no_coalesce", gate["with"])
        self.assertIn("vars.CI_POSTMERGE_BATCH_MINUTES || '30'", gate["with"]["hold_minutes"])
        self.assertEqual(gate["with"]["run_direct_pushes"], "true")
        return j

    def test_cmux_next_gate_feeds_push_head_preflight(self) -> None:
        j = self.check_gate("cmux-next.yml", "cmux-next-postmerge-batch")
        pre = j["push-head-preflight"]
        self.assertEqual(pre["needs"], ["postmerge-batch"])
        # A skipped gate (flag off) must not skip the preflight.
        self.assertTrue(pre["if"].startswith("${{ !cancelled()"), pre["if"])
        step = pre["steps"][0]
        self.assertEqual(step["env"]["POSTMERGE_BATCH_RUN"], "${{ needs.postmerge-batch.outputs.run }}")

    def test_machine_channel_gate_feeds_plan(self) -> None:
        j = self.check_gate("cmux-machine-channel.yml", "cmux-machine-channel-postmerge-batch")
        plan = j["plan"]
        self.assertEqual(plan["needs"], ["postmerge-batch"])
        self.assertTrue(plan["if"].startswith("${{ !cancelled() && needs.postmerge-batch.outputs.run != 'false' && "),
                        plan["if"])
        # Every other root job of the channel hangs off plan, so a skipped plan builds nothing.
        for name, job in j.items():
            if name in ("plan", "postmerge-batch"):
                continue
            with self.subTest(job=name):
                self.assertTrue(job.get("needs"), f"{name} is a root: it would run on a batched push")


class PreflightStep(unittest.TestCase):
    """Runs push-head-preflight's script with the remote head equal to this push (no supersede)."""

    def run_step(self, batch_run: str | None) -> str:
        script = jobs("cmux-next.yml")["push-head-preflight"]["steps"][0]["run"]
        with tempfile.TemporaryDirectory() as d:
            fake = Path(d) / "git"
            fake.write_text("#!/bin/sh\necho 'aaaa\trefs/heads/feat-cmux-next'\n")
            fake.chmod(0o755)
            out = Path(d) / "out"
            env = {**os.environ, "PATH": f"{d}:{os.environ['PATH']}", "EVENT_NAME": "push",
                   "REF": "refs/heads/feat-cmux-next", "SHA": "aaaa", "REPOSITORY": "o/r",
                   "SERVER_URL": "https://example.invalid", "GH_TOKEN": "t", "GITHUB_OUTPUT": str(out),
                   "POSTMERGE_BATCH_RUN": batch_run}
            if batch_run is None:
                del env["POSTMERGE_BATCH_RUN"]
            subprocess.run(["bash", "-c", script], env=env, check=True, capture_output=True, timeout=30)
            return out.read_text()

    def test_flag_off_answers_as_before(self) -> None:
        self.assertEqual(self.run_step(""), "current=true\n")

    def test_flag_off_without_the_env_answers_as_before(self) -> None:
        # set -u: a caller (or a test) that passes no POSTMERGE_BATCH_RUN must not fail the step.
        self.assertEqual(self.run_step(None), "current=true\n")

    def test_window_run_is_current(self) -> None:
        self.assertEqual(self.run_step("true"), "current=true\n")

    def test_coalesced_push_is_not_current(self) -> None:
        self.assertEqual(self.run_step("false"), "current=false\n")


if __name__ == "__main__":
    unittest.main()
