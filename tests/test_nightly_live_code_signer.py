#!/usr/bin/env python3
"""Demand replay before an optional sign-live-code-variant job requests a trusted Mac."""

import json
import os
import runpy
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]


class LiveCodeSignerAdmission(unittest.TestCase):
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
                self.assertLessEqual(len(paths), 9)
                return [call.args[0] for call in sleep.call_args_list]

        primary = "nightly-next-one"
        running = (primary, "in_progress")
        self.assertEqual(replay(running, running), [300])
        self.assertEqual(replay(running, (primary, "completed")), [])
        # 49252202619 was uploading its packed app when 49244041173 requested a signer.
        builder = ("nightly-next-build", "in_progress")
        pack = next(s for s in jobs[builder[0]]["steps"] if s.get("id") == "prebuild-pack")
        packed = {"name": pack["name"], "conclusion": "success"}
        self.assertEqual(replay(running, builder, steps=[packed]), [300])
        self.assertEqual(replay(builder, running, steps=[packed]), [300])
        self.assertEqual(replay(builder, steps=[packed]), [])
        self.assertEqual(replay(running, ("nightly-next-prebuild", "in_progress"), steps=[packed]), [])
        self.assertEqual(replay(running, (builder[0], "completed"), steps=[packed]), [])
        for conclusion in (None, "skipped", "failure"):
            self.assertEqual(replay(running, builder, steps=[dict(packed, conclusion=conclusion)]), [])
        self.assertEqual(replay((primary, "queued")), [300])
        self.assertEqual(replay(("pick-nightly-next-signer", "in_progress")), [300])
        self.assertEqual(replay((primary, "unreadable")), [])
        self.assertEqual(replay(("nightly-next-one-presign", "in_progress")), [])
        self.assertEqual(replay(), [])
        self.assertEqual(replay(*[("unrelated", "in_progress")] * 10), [])


if __name__ == "__main__":
    unittest.main()
