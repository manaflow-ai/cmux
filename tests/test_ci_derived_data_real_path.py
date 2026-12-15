#!/usr/bin/env python3
"""ci-macos.yml exports each job's DerivedData by its real path, so the app-host checks accept it on any runner.

A runner whose work folder is a link (its _work on another volume) spells $RUNNER_TEMP through that link.
scripts/ci/app-host-processes.sh cmux_validate_app_host_derived_data refuses a path that is not its own real path
("FAIL: app-host DerivedData path changed identity"), so every app-host shard on such a runner failed on main
(run 49424606048, job 152203193289). Each "Prepare isolated DerivedData" step is run here with RUNNER_TEMP spelled
through a link, and the path it exports must pass that check.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "ci-macos.yml"
HELPER = ROOT / "scripts" / "ci" / "app-host-processes.sh"
EXPORT = 'echo "CMUX_DERIVED_DATA_PATH=$DERIVED_DATA_PATH" >> "$GITHUB_ENV"'


def derived_data_steps() -> list[tuple[str, str, str]]:
    found = []
    for job, body in (yaml.safe_load(WORKFLOW.read_text()).get("jobs") or {}).items():
        for step in body.get("steps") or []:
            run = str(step.get("run") or "")
            if EXPORT in run:
                found.append((job, str(step.get("name")), run.replace("${{ matrix.shard }}", "1")))
    return found


class DerivedDataRealPath(unittest.TestCase):
    def test_every_step_is_found(self) -> None:
        self.assertGreaterEqual(len(derived_data_steps()), 5)

    def test_the_exported_path_passes_the_app_host_identity_check_through_a_linked_runner_temp(self) -> None:
        for job, name, run in derived_data_steps():
            with self.subTest(job=job, step=name), tempfile.TemporaryDirectory() as tmp:
                real = Path(tmp) / "volume" / "_temp"
                real.mkdir(parents=True)
                linked = Path(tmp) / "runner-work"
                linked.symlink_to(real.parent)
                env_file = Path(tmp) / "github_env"
                env = {**os.environ, "RUNNER_TEMP": str(linked / "_temp"), "GITHUB_ENV": str(env_file),
                       "GITHUB_RUN_ID": "7", "GITHUB_RUN_ATTEMPT": "1", "CMUX_APP_HOST_SHARD": "1"}
                subprocess.run(["bash", "-c", run], env=env, check=True)
                exported = dict(line.split("=", 1) for line in env_file.read_text().splitlines())
                path = exported["CMUX_DERIVED_DATA_PATH"]
                check = subprocess.run(
                    ["bash", "-c", 'source "$1"; cmux_validate_app_host_derived_data "$2"', "_", str(HELPER), path],
                    capture_output=True, text=True)
                self.assertEqual(check.returncode, 0, f"{path}: {check.stderr.strip()}")


if __name__ == "__main__":
    unittest.main()
