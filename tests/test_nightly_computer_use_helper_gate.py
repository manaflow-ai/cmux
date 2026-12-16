#!/usr/bin/env python3
"""The nightly-next final publication gate refuses an app without the Computer Use helper.

2026-12-16: cmux#85807 broke the macOS-only cmux-computer-use crate. Nightly run 49876653763 logged
"screen-sharing-helper failed (status 101)" and only warned ("uses the app's in-process Screen Sharing
fallback"), and seven NIGHTLY builds (4983966561801..4987665376301, f5a96d9..f0fc2b5) shipped without
Contents/Library/cmux NIGHTLY Helper.app. Computer Use has no in-process fallback, so every display look on them
failed with computer_use_unavailable.

The helper BUILD stays non-blocking (cmux#59422, tests/test_nightly_component_fallbacks.py); publishing an app
without the helper is refused (scripts/ci/nightly-steps/publish-require-computer-use-helper.sh), and the refusal
reason names the failed helper build step and its log. refusal_reason is what report-nightly-failure turns into
the nightly failure issue.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/ci/nightly-steps/publish-require-computer-use-helper.sh"
GATE = ROOT / "scripts/ci/nightly-steps/publish-final-gate.sh"
STEP = "Bundle the OptChat Chief and the iPhone host"
JOB_URL = "https://github.com/o/r/actions/runs/7/job/11"


def make_app(root: Path, helper: bool, name: str = "cmux NIGHTLY") -> Path:
    app = root / "signed" / f"{name}.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    if helper:
        exe = app / f"Contents/Library/{name} Helper.app/Contents/MacOS/cmux-screen-sharing"
        exe.parent.mkdir(parents=True)
        exe.write_bytes(b"\0")
        exe.chmod(0o755)
    return app


class ComputerUseHelperGate(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        # gh: the writer variable reads "mac"; the run's jobs list answers the helper build step's job url.
        gh = bin_dir / "gh"
        gh.write_text(
            "#!/usr/bin/env bash\n"
            'case "$*" in\n'
            f'  *actions/runs/7/jobs*) echo "{JOB_URL}#step:41:1" ;;\n'
            "  *actions/variables/NIGHTLY_NEXT_WRITER*) echo mac ;;\n"
            "  *) exit 1 ;;\n"
            "esac\n")
        gh.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", TRACK="nightly-next", WRITER_TOKEN="t",
                        RUNNER_TEMP=str(self.tmp), GITHUB_REPOSITORY="o/r", GITHUB_RUN_ID="7",
                        GITHUB_OUTPUT=str(self.tmp / "out"), GITHUB_STEP_SUMMARY=str(self.tmp / "sum"),
                        SOURCE="own", NIGHTLY_BUILD="4987665376301", BUILD_SHA="f0fc2b5",
                        WRITER_READ_BACKOFF_SECONDS="0", PUBLISH_TOOLING=str(ROOT / "scripts"),
                        NIGHTLY_OUT=str(self.tmp / "nightly-out"))
        self.env.pop("NIGHTLY_NEXT_SWITCH_READER", None)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def check(self, app: Path | None) -> subprocess.CompletedProcess:
        env = dict(self.env)
        if app is None:
            env.pop("CHANNEL_APP_PATH", None)
        else:
            env["CHANNEL_APP_PATH"] = str(app)
        return subprocess.run(["bash", str(CHECK)], env=env, cwd=self.tmp, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60)

    def test_an_app_without_the_helper_is_refused_naming_the_build_step_and_its_log(self) -> None:
        (self.tmp / "nightly-stale-parts").write_text(
            "cmux-screen-sharing\tthe Screen Sharing helper failed to build; the nightly uses the app's in-process "
            "Screen Sharing fallback\n")
        out = self.check(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 3, out.stdout + out.stderr)
        self.assertIn("the Computer Use helper is missing: cmux NIGHTLY.app", out.stdout)
        self.assertIn("computer_use_unavailable", out.stdout)
        self.assertIn(f"step '{STEP}'", out.stdout)
        self.assertIn(f"{JOB_URL}#step:41:1", out.stdout)
        self.assertIn("nightly-helper-builds/screen-sharing-helper.log", out.stdout)
        self.assertIn("the Screen Sharing helper failed to build", out.stdout)

    def test_an_app_with_the_helper_passes(self) -> None:
        out = self.check(make_app(self.tmp, helper=True))
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("carries it", out.stdout)

    def test_a_helper_without_its_executable_is_refused(self) -> None:
        app = make_app(self.tmp, helper=False)
        (app / "Contents/Library/cmux NIGHTLY Helper.app/Contents/MacOS").mkdir(parents=True)
        self.assertEqual(self.check(app).returncode, 3)

    def test_nothing_to_read_is_not_a_refusal(self) -> None:
        out = self.check(None)
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("no DMG", out.stdout)

    def gate(self, app: Path) -> tuple[subprocess.CompletedProcess, str]:
        env = dict(self.env, CHANNEL_APP_PATH=str(app))
        out = subprocess.run(["bash", str(GATE)], env=env, cwd=self.tmp, capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=120)
        output = self.tmp / "out"
        return out, output.read_text() if output.exists() else ""

    def test_the_final_gate_refuses_a_bundle_without_the_helper(self) -> None:
        out, outputs = self.gate(make_app(self.tmp, helper=False))
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused=true\n", outputs)
        self.assertIn("refusal_reason=the Computer Use helper is missing", outputs)
        self.assertIn(f"step '{STEP}'", outputs)
        self.assertIn("::error title=Publication refused::", out.stdout)

    def test_the_final_gate_publishes_a_bundle_with_the_helper(self) -> None:
        out, outputs = self.gate(make_app(self.tmp, helper=True))
        self.assertIn("Computer Use helper: cmux NIGHTLY.app carries it", out.stdout)
        self.assertNotIn("Computer Use helper is missing", outputs)
        self.assertNotIn("Computer Use helper is missing", out.stdout)
        self.assertNotIn("refused=true", outputs)

    def test_the_helper_build_stays_non_blocking(self) -> None:
        bundle = (ROOT / "scripts/ci/nightly-steps/app-bundle-chief-and-mobile-host.sh").read_text()
        self.assertIn("stale-part.sh cmux-screen-sharing", bundle)


if __name__ == "__main__":
    unittest.main()
