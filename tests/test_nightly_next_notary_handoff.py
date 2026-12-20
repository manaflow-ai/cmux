#!/usr/bin/env python3
"""A bounded nightly-next notarization wait that runs out leaves a recovery artifact.

nightly.yml waits for Apple in the build job on nightly-next. When the wait
runs out, notarize-nightly-dmg.sh records the submission with
wait_timed_out=true (notarytool itself exited nonzero), and the recovery step
must still package it for the next nightly-next run. A submission that failed
for any other reason must not be handed off.
"""

import json
import os
from pathlib import Path
import re
import functools
import subprocess
import tempfile
import unittest

import yaml
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import nightly_text  # noqa: E402

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


@functools.lru_cache(maxsize=1)
def _prepare_step_and_env_cached() -> tuple[str, tuple[tuple[str, str], ...]]:
    # The step runs scripts/ci/nightly-steps/prepare-notarization-recovery.sh; nightly_text() puts it back inline.
    steps = _safe_load_yaml(nightly_text())["jobs"]["build-sign-notarize-nightly"]["steps"]
    step = next(s for s in steps if s.get("name") == "Prepare pending notarization recovery artifact")
    step_env = tuple((k, gh_expressions.EXPRESSION.sub("fixture", str(v))) for k, v in (step.get("env") or {}).items())
    return gh_expressions.EXPRESSION.sub("fixture", step["run"]), step_env


def prepare_step_and_env() -> tuple[str, dict[str, str]]:
    script, step_env = _prepare_step_and_env_cached()
    return script, dict(step_env)


def run_prepare(state_extra: dict[str, str]) -> subprocess.CompletedProcess[str]:
    temp = Path(tempfile.mkdtemp())
    # The step runs from the repository root in nightly.yml and calls
    # ./scripts/ci/archive-recovery-app.sh; give the fixture folder the same scripts.
    (temp / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
    dmg = temp / "cmux-nightly-next-macos-arm64.dmg"
    dmg.write_bytes(b"signed dmg")
    app = temp / "cmux NEXT.app"
    (app / "Contents").mkdir(parents=True)
    (Path(f"{dmg}.notarization.log")).write_text("log\n")
    sha = subprocess.run(["shasum", "-a", "256", str(dmg)], capture_output=True, text=True, check=True).stdout.split()[0]
    state = {
        "submission_id": "fixture-id",
        "status": "In Progress",
        "dmg_path": str(dmg),
        "dmg_sha256": sha,
        "submit_exit": "0",
        "immutable_path": str(temp / "cmux-nightly-next-macos-arm64-1.dmg"),
        "release_tag": "nightly-next",
        "dmg_prefix": "cmux-nightly-next-macos",
        "variant": "arm64",
        # notarize-nightly-dmg.sh records CMUX_CHANNEL: cmux NEXT signs as `next`.
        "channel": "next",
        "output_file": f"{dmg}.notarization.log",
    }
    state.update(state_extra)
    Path(f"{dmg}.notarization.state").write_text("".join(f"{k}={v}\n" for k, v in state.items()))
    script, step_env = prepare_step_and_env()
    env = dict(
        {**os.environ, **step_env},
        GITHUB_RUN_ID="fixture",
        GITHUB_RUN_ATTEMPT="fixture",
        NIGHTLY_DMG_RELEASE=str(dmg),
        CHANNEL_APP_PATH=str(app),
        CHANNEL="nightly",
        SIGN_CHANNEL="next",
        NIGHTLY_VARIANT="arm64",
        CHANNEL_RELEASE_TAG="nightly-next",
        NIGHTLY_BUILD="1",
    )
    result = subprocess.run(["bash", "-c", script], cwd=temp, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    result.manifest = temp / "cmux-nightly-notarization-recovery.json"  # type: ignore[attr-defined]
    return result


class NightlyNextNotaryHandoffTests(unittest.TestCase):
    def test_submit_only_state_is_handed_off(self):
        result = run_prepare({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.manifest.read_text())["submission_id"], "fixture-id")

    def test_timed_out_wait_is_handed_off(self):
        result = run_prepare({"submit_exit": "1", "wait_timed_out": "true"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.manifest.read_text())["submission_id"], "fixture-id")

    def test_state_from_another_signing_channel_is_not_handed_off(self):
        result = run_prepare({"channel": "nightly"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match the build", result.stderr)

    def test_failed_submit_is_not_handed_off(self):
        result = run_prepare({"submit_exit": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing automatic continuation", result.stderr)
        self.assertFalse(result.manifest.exists())


if __name__ == "__main__":
    unittest.main()
