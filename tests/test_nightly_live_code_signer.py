#!/usr/bin/env python3
"""Demand replay before optional live-code and delta jobs request a trusted Mac."""

import json
import os
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]


class LiveCodeSignerAdmission(unittest.TestCase):
    def test_failed_delta_prebuild_still_yields_and_rechecks_the_feed(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        prep = jobs["build-nightly-deltas"]
        delay, check = prep["steps"][-2:]
        # 49284630198 failed its download after 49282795319 packed. The default
        # success() skipped the final check and the fallback requested a signer.
        guard = "!cancelled() && steps.delta-tools.outcome == 'success' && needs.published-build.outputs.track == 'nightly-next'"
        self.assertEqual(check["if"], guard)
        delay_guard = "!cancelled() && steps.precheck-feed.outputs.superseded != 'true' && steps.delta-tools.outcome == 'success' && needs.published-build.outputs.track == 'nightly-next'"
        self.assertEqual(delay["if"], delay_guard + " && matrix.variant == 'arm64' && (vars.NIGHTLY_NEXT_SIGNERS || '2') == '2'")
        checkout = next(step for step in prep["steps"] if step.get("id") == "delta-tools")
        self.assertEqual(checkout["with"]["ref"], "${{ github.sha }}")
        self.assertEqual(checkout["with"]["path"], ".publish-tooling")
        self.assertEqual(checkout["with"]["sparse-checkout"], "scripts")
        self.assertTrue(delay["continue-on-error"])
        self.assertEqual(delay["timeout-minutes"], 6)
        self.assertEqual(delay["env"], {"GH_TOKEN": "${{ github.token }}"})
        primary = jobs["prepare-live-code-variant"]["steps"][-1]
        self.assertEqual(delay["run"], primary["run"].replace("scripts/", ".publish-tooling/scripts/"))
        self.assertEqual(prep["outputs"]["skip"], "${{ steps.deltas-yield.outputs.skip }}")
        self.assertIn("needs.build-nightly-deltas.outputs.skip != 'true'", jobs["generate-nightly-deltas"]["if"])
        self.assertEqual(check["id"], "deltas-yield")
        script = check["run"].split()[1].split(".publish-tooling/")[1]
        with patch.object(sys, "path", sys.path.copy()):
            decide = runpy.run_path(str(ROOT / script))["main"]
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "outputs"
            args = ["--repo", "owner/repo", "--feed", "unused", "--signers", "2", "--build", "4927483815001"]
            for live, skip in [("4927879566101", "true"), ("4927483815001", "false"), ("", "false")]:
                out.write_text("")
                with patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
                    self.assertEqual(decide(args, feed=lambda _: f"<item><version>{live}</version></item>"), 0)
                self.assertEqual(out.read_text().strip(), f"skip={skip}")

    def test_yield_before_requesting_the_signer(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        prep = jobs["prepare-live-code-variant"]
        self.assertEqual(prep["permissions"]["actions"], "read")
        self.assertIn("prepare-live-code-variant", jobs["sign-live-code-variant"]["needs"])
        upload, step = prep["steps"][-2:]
        self.assertEqual(upload["name"], "Upload the grafted variant")
        self.assertTrue(step["continue-on-error"])
        self.assertEqual(step["env"], {"GH_TOKEN": "${{ github.token }}"})
        self.assertEqual(step["run"], "python3 -I scripts/live-code/yield-signer.py")

        def replay(*states, steps=()):
            runs = [{"id": 0, "status": "in_progress"}]
            runs.extend({"id": i, "status": "queued" if status == "queued" else "in_progress"}
                        for i, (_, status) in enumerate(states, 1))
            runs.insert(0, {"id": 999, "status": "completed"})
            paths = []

            def read(cmd, **kwargs):
                self.assertEqual(cmd[:2], ["gh", "api"])
                self.assertLessEqual(kwargs["timeout"], 5)
                path = cmd[2]
                paths.append(path)
                if "workflows/nightly.yml/runs" in path:
                    self.assertIn("branch=nightly-next", path)
                    self.assertNotIn("status=", path)
                    return json.dumps({"workflow_runs": runs})
                index = int(path.split("/runs/")[1].split("/")[0])
                self.assertNotEqual(index, 0)  # this variant's own run
                name, status = states[index - 1]
                if status == "unreadable":
                    raise subprocess.TimeoutExpired(cmd, 5)
                return json.dumps({"jobs": [{"name": name, "status": status, "steps": steps}]})

            env = {"GITHUB_RUN_ID": "0", "GITHUB_REPOSITORY": "owner/repo"}
            with patch.dict(os.environ, env), patch.object(subprocess, "check_output", read), \
                    patch("time.sleep") as sleep:
                runpy.run_path(str(ROOT / step["run"].split()[-1]), run_name="__main__")
                self.assertTrue(paths)
                calls = [call.args[0] for call in sleep.call_args_list]
                self.assertLessEqual(len(paths), 9 * (len(calls) + 1))
                return calls

        primary = "nightly-next-one"
        running = (primary, "in_progress")
        self.assertEqual(replay(running, running), [120] * 10)
        self.assertEqual(replay(running, (primary, "completed")), [])
        # 49252202619 was uploading its packed app when 49244041173 requested a signer.
        builder = ("nightly-next-build", "in_progress")
        pack = next(s for s in jobs[builder[0]]["steps"] if s.get("id") == "prebuild-pack")
        packed = {"name": pack["name"], "conclusion": "success"}
        self.assertEqual(replay(running, builder, steps=[packed]), [120] * 10)
        self.assertEqual(replay(builder, running, steps=[packed]), [120] * 10)
        self.assertEqual(replay(builder, steps=[packed]), [])
        self.assertEqual(replay(running, ("nightly-next-prebuild", "in_progress"), steps=[packed]), [])
        self.assertEqual(replay(running, (builder[0], "completed"), steps=[packed]), [])
        # A build not yet packed wants a signer before the variant's ~19 min signing would end: it counts too.
        for conclusion in (None, "skipped", "failure"):
            self.assertEqual(replay(running, builder, steps=[dict(packed, conclusion=conclusion)]), [120] * 10)
        self.assertEqual(replay((primary, "queued")), [120] * 10)
        self.assertEqual(replay(("pick-nightly-next-signer", "in_progress")), [120] * 10)
        self.assertEqual(replay((primary, "unreadable")), [])
        self.assertEqual(replay(("nightly-next-one-presign", "in_progress")), [])
        self.assertEqual(replay(), [])
        self.assertEqual(replay(*[("unrelated", "in_progress")] * 10), [])


if __name__ == "__main__":
    unittest.main()
