#!/usr/bin/env python3
"""The warm checkout keeps cmux-infra's scripts/ci over the workspace (nightly run 48388771012, 12-09).

cmux-infra#3673/#3676 never ran there: warm-checkout.sh's `git clean` + `reset --hard` put cmux's pinned scripts/ci
back after the overlay step, so app-build-release.sh ran the pre-fix preflight and the CCmuxAppFFI checksum error stood.

Run: cmux-ci test -- python3 tests/test_warm_checkout_relays_infra_overlay.py (bash and git only).
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEPS = ROOT / "scripts/ci/nightly-steps"
SHA = "a" * 40


def git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", *args], cwd=cwd, check=True, capture_output=True)


class Relay(unittest.TestCase):
    def setUp(self) -> None:
        self._t = tempfile.TemporaryDirectory()
        self.addCleanup(self._t.cleanup)
        t = Path(self._t.name)
        self.ws, self.tmp = t / "ws", t / "tmp"
        self.tool = self.ws / ".publish-tooling"
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.tool / "scripts/ci").mkdir(parents=True)
        self.tmp.mkdir()
        # .publish-tooling: the workflow commit's scripts, committed, then cmux-infra's laid over them.
        for name in ("spm_artifact_preflight.py", "same.sh"):
            (self.tool / "scripts/ci" / name).write_text("pinned\n")
        git(self.tool, "init", "-q")
        git(self.tool, "add", "-A")
        git(self.tool, "commit", "-qm", "workflow commit")
        (self.tool / "scripts/ci/spm_artifact_preflight.py").write_text("fixed\n")
        (self.tool / "scripts/ci/new_in_infra.py").write_text("new\n")
        (self.tool / ".cmux-infra-scripts.list").write_text(
            "scripts/ci/new_in_infra.py\n"
            "scripts/ci/same.sh\n"
            "scripts/ci/spm_artifact_preflight.py\n"
        )
        # The workspace after the warm checkout: the build sha's pinned copies, and a file only cmux has.
        for name in ("spm_artifact_preflight.py", "same.sh"):
            (self.ws / "scripts/ci" / name).write_text("pinned\n")
        (self.ws / "scripts/ci/cmux_only.sh").write_text("cmux\n")

    def run_relay(self, **env: str) -> subprocess.CompletedProcess:
        e = {**os.environ, "GITHUB_WORKSPACE": str(self.ws), "RUNNER_TEMP": str(self.tmp)}
        e.pop("CI_INFRA_SHA", None)
        e.update(env)
        return subprocess.run(["bash", str(STEPS / "relay-infra-overlay.sh")], env=e, text=True,
                              capture_output=True, check=True)

    def run_relay_unchecked(self, **env: str) -> subprocess.CompletedProcess:
        e = {**os.environ, "GITHUB_WORKSPACE": str(self.ws), "RUNNER_TEMP": str(self.tmp)}
        e.pop("CI_INFRA_SHA", None)
        e.update(env)
        return subprocess.run(["bash", str(STEPS / "relay-infra-overlay.sh")], env=e, text=True,
                              capture_output=True, check=False)

    def read(self, rel: str) -> str:
        return (self.ws / rel).read_text()

    def test_infras_files_go_back_over_the_workspace(self) -> None:
        r = self.run_relay(CI_INFRA_SHA=SHA)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "fixed\n")
        self.assertEqual(self.read("scripts/ci/new_in_infra.py"), "new\n")
        self.assertEqual(self.read("scripts/ci/cmux_only.sh"), "cmux\n")
        self.assertEqual(self.read("scripts/ci/same.sh"), "pinned\n")
        self.assertIn("infra overlay re-laid after the warm checkout: 3 file(s)", r.stdout)

    def test_a_job_with_no_overlay_is_left_alone(self) -> None:
        r = self.run_relay()
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "pinned\n")
        self.assertNotIn("::warning", r.stdout)

    def test_a_mirror_served_tooling_without_git_uses_the_provenance_list(self) -> None:
        subprocess.run(["mv", str(self.tool / ".git"), str(self.tmp / "gone")], check=True)
        r = self.run_relay(CI_INFRA_SHA=SHA)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "fixed\n")
        self.assertEqual(self.read("scripts/ci/new_in_infra.py"), "new\n")
        self.assertNotIn("::warning", r.stdout)

    def test_a_missing_trusted_file_fails_by_name_before_copying(self) -> None:
        (self.tool / "scripts/ci/new_in_infra.py").unlink()
        r = self.run_relay_unchecked(CI_INFRA_SHA=SHA)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("new_in_infra.py", r.stdout)
        self.assertEqual(self.read("scripts/ci/spm_artifact_preflight.py"), "pinned\n")


class Wiring(unittest.TestCase):
    def test_the_warm_checkout_calls_it_after_the_reset(self) -> None:
        text = (STEPS / "warm-checkout.sh").read_text()
        self.assertIn("relay-infra-overlay.sh", text)
        self.assertLess(text.index('git reset -q --hard "$BUILD_SHA"'), text.index("relay-infra-overlay.sh"))

    def test_ci_infra_overlay_records_the_trusted_files_for_mirror_checkouts(self) -> None:
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn(".cmux-infra-scripts.list", text)
        self.assertIn('find "$src" -type f -print', text)


if __name__ == "__main__":
    unittest.main()
