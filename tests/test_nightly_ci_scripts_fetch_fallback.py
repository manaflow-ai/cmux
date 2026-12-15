#!/usr/bin/env python3
"""Nightly hand-off jobs can fetch their tooling and overlay when Git stalls."""
from __future__ import annotations

import os
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
OVERLAY = ROOT / ".github/scripts/nightly/ci-infra-overlay.sh"
TOOLING = ".publish-tooling"
MIRROR = "./.github/actions/mirror-checkout"
HANDOFF_JOBS = ("nightly-next-one", "nightly-next-prebuild", "nightly-next-build", "nightly-next-hedge")


def jobs() -> dict:
    return yaml.safe_load(WF.read_text(encoding="utf-8"))["jobs"]


def is_github_checkout(step: dict) -> bool:
    return str(step.get("uses", "")).startswith("actions/checkout@")


def tooling(step: dict) -> bool:
    return (step.get("with") or {}).get("path") == TOOLING


class CiScriptsFetchFallback(unittest.TestCase):
    def test_the_overlay_uses_codeload_after_bounded_git_attempts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "checkout"
            dest = workspace / "scripts/ci"
            dest.mkdir(parents=True)
            (dest / "language_boundaries.py").touch()
            source = root / "source"
            (source / "scripts/ci").mkdir(parents=True)
            (source / "scripts/ci/check.sh").write_text("echo overlaid\n")
            pin, infra_sha = "a" * 40, "b" * 40
            (source / ".cmux-infra-sha").write_text(infra_sha)
            with tarfile.open(root / "overlay.tgz", "w:gz") as tar:
                tar.add(source, arcname="cmux")
            commands = {
                "perl": 'test "$3" = 50 || exit 2\necho fetch >> "$RUNNER_TEMP/git-attempts"\nexit 1\n',
                "curl": (
                    'set -eu\n[ "$1" = -q ] && [ "$5" = 60 ] && [ "${10}" = -o ]\n'
                    '[ "${14}" = "https://codeload.github.com/manaflow-ai/cmux/tar.gz/$CI_INFRA_PIN" ]\n'
                    'cp "$RUNNER_TEMP/overlay.tgz" "${11}"\nprintf 200\n'
                ),
                "sleep": "exit 0\n",
            }
            for name, script in commands.items():
                exe = root / name
                exe.write_text("#!/bin/bash\n" + script)
                exe.chmod(0o755)
            exports, summary = root / "env", root / "summary"
            env = {
                **os.environ,
                "PATH": f"{root}:{os.environ['PATH']}",
                "GITHUB_WORKSPACE": str(workspace),
                "GITHUB_ENV": str(exports),
                "GITHUB_STEP_SUMMARY": str(summary),
                "RUNNER_TEMP": tmp,
                "RUNNER_TOOL_CACHE": str(root / "cache"),
                "CI_INFRA_PIN": pin,
            }
            result = subprocess.run(["bash", str(OVERLAY)], cwd=workspace, env=env,
                                    capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((root / "git-attempts").read_text().splitlines(), ["fetch", "fetch"])
            self.assertEqual((dest / "check.sh").read_text(), "echo overlaid\n")
            self.assertIn(f"CI_INFRA_REF_SHA={pin}", exports.read_text())
            self.assertIn("via codeload", summary.read_text())

    def test_a_mirror_checkout_of_the_scripts_falls_back_to_github(self):
        seen = 0
        for name, job in jobs().items():
            steps = job.get("steps", []) or []
            for i, step in enumerate(steps):
                if not (tooling(step) and step.get("uses") == MIRROR):
                    continue
                seen += 1
                self.assertTrue(step.get("continue-on-error"), f"{name}: a stalled mirror must not fail the job")
                self.assertTrue(step.get("timeout-minutes"), f"{name}: the mirror try must be bounded")
                sid = step.get("id")
                self.assertTrue(sid, name)
                fallback = [s for s in steps[i + 1:] if tooling(s) and is_github_checkout(s)]
                self.assertTrue(fallback, f"{name}: no actions/checkout fallback after {sid}")
                if name == "pick-nightly-build-runner" and sid == "mirror-1":
                    self.assertEqual(step["with"].get("ref"), "${{ github.sha }}", name)
                    self.assertEqual(
                        fallback[0]["with"].get("ref"),
                        "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}",
                        name,
                    )
                else:
                    self.assertEqual(fallback[0]["with"].get("ref"), step["with"].get("ref"), name)
                self.assertIn(f"steps.{sid}.outputs.served != 'true'", str(fallback[0].get("if", "")), name)
        self.assertGreater(seen, 0, "no job checks out the scripts from the host mirror; drop this test")

    def test_every_handoff_job_has_a_github_route_for_its_scripts(self):
        all_jobs = jobs()
        for name in HANDOFF_JOBS:
            routes = [s for s in all_jobs[name]["steps"] if tooling(s) and is_github_checkout(s)]
            self.assertTrue(routes, name)
            for s in routes:
                self.assertIn(s["with"].get("ref"), {
                    "${{ github.sha }}",
                    "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}",
                }, name)
                self.assertFalse(s["with"].get("persist-credentials", True), name)


if __name__ == "__main__":
    unittest.main()
