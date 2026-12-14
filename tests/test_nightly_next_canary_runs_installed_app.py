"""The scheduled nightly-next canary runs the app a person runs: copied out of the DMG.

Launched straight from the read-only, compressed DMG mount, a cold start pages the whole bundle
through hdiutil: on hosted runners the control socket took over 45 s to appear and the first
calls then missed the app's 2 s deadline, so every scheduled canary failed on good builds
(#22648) while the same build passed from local disk in nightly.yml's pre-publication canary.
"""

import os
import pathlib
import re
import subprocess
import tempfile
import time
import unittest

import yaml

WORKFLOW = pathlib.Path(__file__).resolve().parents[1] / ".github/workflows/nightly-next-canary.yml"


def step(text: str, name: str) -> str:
    match = re.search(rf"^      - name: {re.escape(name)}\n(.*?)(?=^      - name: |\Z)", text, re.M | re.S)
    if not match:
        raise AssertionError(f"no step {name!r}")
    return match.group(1)


class CanaryRunsTheInstalledApp(unittest.TestCase):
    def setUp(self) -> None:
        self.text = WORKFLOW.read_text(encoding="utf-8")
        self.check = step(self.text, "Check Gatekeeper and the notary tickets")

    def test_the_app_output_is_a_copy_on_local_disk_not_the_mount(self) -> None:
        outputs = re.findall(r'echo "app=([^"]*)" >> "\$GITHUB_OUTPUT"', self.check)
        self.assertEqual(outputs, ["$installed"])
        self.assertIn('mktemp -d "$RUNNER_TEMP/canary-app.XXXXXX"', self.check)
        self.assertIn('installed="$install_root/$(basename "$app")"', self.check)
        self.assertIn('echo "install_root=$install_root" >> "$GITHUB_OUTPUT"', self.check)
        self.assertNotIn("canary-mount", self.check.split('installed="', 1)[1].split("\n", 1)[0])

    def test_the_copy_is_made_with_ditto_and_passes_gatekeeper_itself(self) -> None:
        copy = self.check.index('ditto "$app" "$installed"')
        self.assertLess(self.check.index('spctl -a -vv --type execute "$app"'), copy)
        self.assertGreater(self.check.index('spctl -a -vv --type execute "$installed"'), copy)
        self.assertGreater(self.check.index('codesign --verify --deep --strict "$installed"'), copy)

    def test_copy_failure_does_not_issue_a_broken_dmg_verdict(self) -> None:
        # Runs 48781698838 and 48784556838: Gatekeeper accepted the app;
        # ditto then hit EPERM copying web resources, yet the DMG was called bad.
        copy = self.check.split('if ! ditto "$app" "$installed"; then', 1)[1].split("\n          fi", 1)[0]
        self.assertIn('echo "copy_failed=true" >> "$GITHUB_OUTPUT"', copy)
        self.assertIn("exit 1", copy)
        broken = step(self.text, "Record a broken DMG")
        self.assertIn("steps.app.outputs.copy_failed != 'true'", broken)
        self.assertIn('echo "verdict=fail"', broken)
        self.assertIn("needs.canary.outputs.verdict == 'fail'", self.text)

    def test_the_canary_launches_the_app_output_and_never_the_mount(self) -> None:
        run = step(self.text, "Run the canary")
        self.assertIn("APP: ${{ steps.app.outputs.app }}", run)
        self.assertNotIn("canary-mount", run)

    def test_checked_marker_is_saved_only_after_durable_dispatch(self) -> None:
        canary = self.text.split("  # The durable verdict", 1)[0]
        verdict = self.text.split("  verdict:\n", 1)[1]
        self.assertNotIn("actions/cache/save", canary)
        dispatch = verdict.index("- name: Write the verdict to R2")
        marker = verdict.index("- name: Record the checked verdict")
        self.assertLess(dispatch, marker)
        self.assertIn("HTTP (403|429)", verdict)
        self.assertIn("API rate limit exceeded", verdict)
        self.assertIn("after three rate-limit retries", verdict)
        self.assertIn("exit 1", verdict[verdict.index("- name: Write the verdict to R2"):marker])

    def test_rate_limited_dispatch_does_not_warn_and_continue(self) -> None:
        verdict = self.text.split("  verdict:\n", 1)[1]
        dispatch = verdict[verdict.index("- name: Write the verdict to R2"):]
        self.assertNotIn("could not dispatch nightly-next-verdict.yml on nightly-next; build", dispatch)
        self.assertIn("build $BUILD remains unchecked", dispatch)


class VerdictWaitsOutTheReserveHold(unittest.TestCase):
    """Run 49169137580: the canary passed build 4916458164301, and the api_call_log gh shim held the verdict dispatch
    ("held for NIGHTLY attest and publish until <reset>") three times in 45 s, 169 s before the reset; the build stayed
    unchecked. The dispatch now waits for the reset the hold names, within GH_BUDGET_WAIT_MAX_SECONDS."""

    def run_dispatch(self, holds: int, reset_in: int, budget: int) -> tuple[subprocess.CompletedProcess, list[str]]:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        script = next(s["run"] for s in jobs["verdict"]["steps"] if s.get("name") == "Write the verdict to R2")
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "bin").mkdir()
            reset = int(time.time()) + reset_in
            (root / "bin/gh").write_text(
                "#!/usr/bin/env bash\n"
                f'n=$(cat "{root}/calls" 2>/dev/null || echo 0); echo $((n + 1)) > "{root}/calls"\n'
                f'if [ "$n" -lt {holds} ]; then echo "gh: API rate limit exceeded: this token\'s hour has 0 core calls '
                f'left, held for NIGHTLY attest and publish until {reset} (scripts/ci/api_call_log/gh, '
                'API_CALL_LOG_RESERVE_FLOOR=200)" >&2; exit 1; fi\n')
            (root / "bin/gh").chmod(0o755)
            # sleep records how long the step asked to wait, and returns at once.
            (root / "bin/sleep").write_text(f'#!/usr/bin/env bash\necho "$1" >> "{root}/slept"\n')
            (root / "bin/sleep").chmod(0o755)
            env = {**os.environ, "PATH": f"{root}/bin:{os.environ['PATH']}", "BUILD": "4916458164301",
                   "VERDICT": "pass", "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "1",
                   "GH_BUDGET_WAIT_MAX_SECONDS": str(budget)}
            result = subprocess.run(["bash", "-e", "-c", script], env=env, text=True, capture_output=True, timeout=30)
            slept = (root / "slept").read_text().split() if (root / "slept").exists() else []
            return result, slept

    def test_a_hold_whose_reset_is_in_budget_waits_for_it_and_dispatches(self) -> None:
        result, slept = self.run_dispatch(holds=1, reset_in=169, budget=900)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("requested the pass verdict of build 4916458164301 (attempt 2)", result.stdout)
        self.assertEqual(len(slept), 1)
        self.assertTrue(169 <= int(slept[0]) <= 175, slept)

    def test_a_reset_past_the_budget_keeps_the_short_retries_and_fails_loud(self) -> None:
        result, slept = self.run_dispatch(holds=3, reset_in=1800, budget=900)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(slept, ["15", "30"])
        self.assertIn("build 4916458164301 remains unchecked", result.stdout)


if __name__ == "__main__":
    unittest.main()
