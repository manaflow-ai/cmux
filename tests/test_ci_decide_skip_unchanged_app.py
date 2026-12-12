"""decide-shadow-app-input-digest.sh: skip_unchanged only when the variable is on and the digest is unchanged."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/decide-shadow-app-input-digest.sh"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


def run(tmp: Path, *, skip: str, force: str = "false", event: str = "schedule", same: bool = True) -> dict:
    ci = tmp / "scripts/ci"
    ci.mkdir(parents=True, exist_ok=True)
    (ci / "timeout.sh").write_text('shift; exec "$@"\n')
    (ci / "app_input_digest.py").write_text(
        "import sys\n"
        f"print('d' if {same!r} or sys.argv[2] == 'head' else 'e')\n"
    )
    out = tmp / "out"
    out.write_text("")
    env = {
        **os.environ,
        "HEAD_SHA": "head",
        "PUBLISHED_SHA": "published",
        "SKIP_UNCHANGED_APP": skip,
        "FORCE": force,
        "EVENT_NAME": event,
        "GITHUB_OUTPUT": str(out),
        "GITHUB_STEP_SUMMARY": "/dev/null",
    }
    subprocess.run(["bash", str(SCRIPT)], cwd=tmp, env=env, check=True, capture_output=True)
    return dict(line.split("=", 1) for line in out.read_text().splitlines())


class SkipUnchangedApp(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        subprocess.run(["git", "init", "-q"], cwd=self.tmp, check=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_skips_when_on_and_unchanged(self) -> None:
        got = run(self.tmp, skip="on")
        self.assertEqual(got["would_reuse"], "true")
        self.assertEqual(got["skip_unchanged"], "true")

    def test_off_by_default(self) -> None:
        self.assertEqual(run(self.tmp, skip="")["skip_unchanged"], "false")

    def test_builds_when_the_digest_changed(self) -> None:
        got = run(self.tmp, skip="on", same=False)
        self.assertEqual(got["would_reuse"], "false")
        self.assertEqual(got["skip_unchanged"], "false")

    def test_forced_and_manual_runs_build(self) -> None:
        self.assertEqual(run(self.tmp, skip="on", force="true")["skip_unchanged"], "false")
        self.assertEqual(run(self.tmp, skip="on", event="workflow_dispatch")["skip_unchanged"], "false")

    def test_decide_outputs_read_skip_unchanged(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn(
            "should_build: ${{ steps.app-input-digest.outputs.skip_unchanged != 'true' && ",
            text,
        )
        self.assertIn(
            "should_publish: ${{ steps.app-input-digest.outputs.skip_unchanged == 'true' && 'false' || steps.decide.outputs.should_publish }}",
            text,
        )

    def test_digest_step_passes_the_variable_and_run_kind(self) -> None:
        # A base merge once dropped these and left the switch a no-op.
        text = WORKFLOW.read_text()
        for line in (
            "SKIP_UNCHANGED_APP: ${{ vars.NIGHTLY_SKIP_UNCHANGED_APP }}",
            "FORCE: ${{ steps.decide.outputs.force }}",
            "EVENT_NAME: ${{ github.event_name }}",
        ):
            self.assertIn(line, text)


if __name__ == "__main__":
    unittest.main()
