"""cmux-tui-spec.yml's clippy job never saves a cold, half-built tree under the exact R2 key.

A feat-cmux-next run that ran out of the job's budget while building the frame work contracts' tests saved its
tree under the exact key (cmux-tui-spec-clippy-cargo-v2-641812fe-...). Every later run restored that key exactly
(cache-hit true), so the save chain skipped, the entry never gained the test build, and each run built the frame
work tests cold for ~34 minutes into the budget: "ran out of the job's time budget (cold build)" (job
151389874347, 2026-12-13). A cold run now saves under a per-run partial key that the prefix restore picks up, so
the next run continues the build, and only a run whose test builds finished takes the exact key.
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"


def clippy_steps() -> list[dict]:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["clippy"]["steps"]


def step_id(steps: list[dict], wanted: str) -> dict:
    for item in steps:
        if item.get("id") == wanted:
            return item
    raise AssertionError(f"no step with id {wanted}")


def named(steps: list[dict], wanted: str) -> dict:
    for item in steps:
        if item.get("name") == wanted:
            return item
    raise AssertionError(f"no step named {wanted}")


class ClippyColdResaveTest(unittest.TestCase):
    def setUp(self) -> None:
        self.steps = clippy_steps()

    def test_a_cold_run_marks_the_build_cold(self) -> None:
        for step in (step_id(self.steps, "frame-work"), named(self.steps, "Cloud host identity tests")):
            self.assertIn('echo "CLIPPY_BUILD_COLD=true" >> "$GITHUB_ENV"', step["run"], step["name"])

    def test_a_cold_run_saves_a_partial_key_not_the_exact_one(self) -> None:
        save = named(self.steps, "Save the cargo build to R2")
        self.assertEqual(
            save["with"]["key"],
            "${{ env.CLIPPY_BUILD_COLD == 'true' && steps.r2-cargo-key.outputs.partial-key "
            "|| steps.r2-cargo-key.outputs.target-key }}",
        )

    def test_a_cold_run_after_an_exact_hit_still_saves(self) -> None:
        strip = step_id(self.steps, "r2-cargo-strip")
        self.assertIn(
            "(steps.r2-cargo-target.outputs.cache-hit != 'true' || env.CLIPPY_BUILD_COLD == 'true')", strip["if"]
        )
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", strip["if"])
        held = step_id(self.steps, "r2-cargo-held")
        self.assertIn("env.CLIPPY_BUILD_COLD != 'true'", held["if"])

    def test_the_partial_key_is_restored_by_prefix_and_never_hits_exactly(self) -> None:
        key = step_id(self.steps, "r2-cargo-key")
        with tempfile.TemporaryDirectory() as folder:
            output = pathlib.Path(folder) / "output"
            output.write_text("")
            # The key hashes rustc and cargo versions; stand-ins keep the test off the toolchain.
            tools = pathlib.Path(folder) / "bin"
            tools.mkdir()
            for tool in ("rustc", "cargo"):
                (tools / tool).write_text(f"#!/bin/sh\necho {tool} 1.0.0\n")
                (tools / tool).chmod(0o755)
            env = {**os.environ, "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ID": "49218515648",
                   "GITHUB_WORKSPACE": str(ROOT), "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}"}
            subprocess.run(["bash", "-c", key["run"]], check=True, capture_output=True, text=True, env=env, cwd=ROOT)
            outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
        self.assertTrue(outputs["target-prefix"].startswith("cmux-tui-spec-clippy-cargo-v3-"))
        self.assertEqual(outputs["partial-key"], outputs["target-key"] + "-partial-49218515648")
        self.assertTrue(outputs["partial-key"].startswith(outputs["target-prefix"]))
        restore = step_id(self.steps, "r2-cargo-target")
        self.assertEqual(restore["with"]["restore-keys"], "${{ steps.r2-cargo-key.outputs.target-prefix }}")

    def test_a_base_run_builds_both_frame_work_test_binaries(self) -> None:
        run = step_id(self.steps, "frame-work")["run"]
        self.assertIn('if [[ "$EVENT_NAME" == pull_request && "$BASE_SHA" =~ ^[0-9a-f]{40}$ ]]', run)


if __name__ == "__main__":
    unittest.main()
