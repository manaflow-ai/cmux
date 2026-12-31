#!/usr/bin/env python3
"""classify_failures.py tells a machine failure from a code failure (no network).

The log lines are trimmed from runs of 2026-09-27 whose pull request code was
fine: a product restore that failed (run 36308928998), a runner hook refusal
(run 36312478082), and a CLI that loaded package frameworks from another build
(job 108599057429). The cases also pin that a signature spelled in a step's
echoed script does not count, that the gate jobs exist under the names the
jobs API reports, the at-most-once re-run, and the workflow's trust (it runs
main's script and never checks out the pull request).
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import classify_failures as cf  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/ci-failure-attribution.yml"
ESC = "\x1b"

RESTORE_FAILED = textwrap.dedent(f"""\
    2026-09-27T09:27:44.4138020Z Validated app-host test products for 89e82bd1f4ca15e8655b2edf4dd78873c1bb61be
    2026-09-27T09:27:44.4680740Z glaeda-cmux-runner-hook: take-root: '/private/tmp/cmux-ci-2' is not one of this mini's 1 canonical root(s) (/private/tmp/cmux-ci, /private/tmp/cmux-ci-N or N)
    2026-09-27T09:27:44.4859810Z CMUX_TEST_PRODUCT_RESTORE {{"archive_bytes": 0, "artifact_id": 10928258685, "job": "app-host-unit-tests", "layer_hit": true, "outcome": "failure", "producer_run_attempt": 1}}
    2026-09-27T09:27:44.4886770Z ##[error]Process completed with exit code 2.
    2026-09-27T09:27:45.9700000Z ##[group]Run case "$CMUX_APP_HOST_PREPARATION_OUTCOME" in
    2026-09-27T09:27:45.9706630Z {ESC}[36;1m    echo "::error::Unexpected app-host preparation outcome: $CMUX_APP_HOST_PREPARATION_OUTCOME"{ESC}[0m
    2026-09-27T09:27:45.9710000Z ##[endgroup]
    """)

HOOK_REFUSED = textwrap.dedent("""\
    2026-09-27T10:26:16.9930940Z   pr_refused_retry_runner: glaeda-std-xcode-26.6
    2026-09-27T10:26:17.2532030Z glaeda-cmux-runner-hook: refused: capacity: 0 of 5 units free, swift-package-tests (light) needs 1
    2026-09-27T10:26:17.2547700Z ##[error]glaeda-cmux-runner-hook: refused: capacity: 0 of 5 units free, swift-package-tests (light) needs 1
    2026-09-27T10:26:17.2594190Z ##[error]Process completed with exit code 1.
    2026-09-27T10:26:17.7508430Z glaeda-cmux-runner-hook: no host lock holder to release
    2026-09-27T10:26:17.8437740Z Cleaning up orphan processes
    """)

# The shard's CLI tests failed by the dozen; the dyld line says why.
MIXED_PRODUCTS = textwrap.dedent("""\
    2026-09-27T10:19:26.7431580Z /tmp/cmux-ci-2/src/cmuxTests/CLIAmpLifecycleIntegrationTests.swift:260: error: -[cmuxTests.CLINotifyProcessIntegrationRegressionTests testAmpCancelledTurnSettlesWithoutCompletionNotification] : XCTAssertEqual failed: ("6") is not equal to ("0") - dyld[9231]: Symbol not found: _$s15CMUXAgentLaunch05AgentB18CaptureArgvVerdictO
    2026-09-27T10:19:26.7433260Z   Referenced from: <4150A975-C72E-3C4B-A99A-7113745B2919> /Users/cmux/actions-runner-glaeda-4/_work/_temp/cmux-derived-data-tests-36308928998-2-shard-7/Build/Products/Debug/cmux DEV.app/Contents/Resources/bin/cmux
    2026-09-27T10:19:26.7434490Z   Expected in:     <AEE55255-798E-3AEB-B342-06D79CC6F0CA> /private/tmp/cmux-ci-2/derived-data-compile-admission/Build/Products/Debug/PackageFrameworks/CMUXAgentLaunch_-158D461BD47E196A_PackageProduct.framework/Versions/A/CMUXAgentLaunch_-158D461BD47E196A_PackageProduct
    2026-09-27T10:21:17.5608820Z ✘ Test singleArgumentCommandStringIsSplitShellStyle() recorded an issue at CLITmuxCompatRemoteSplitTests.swift:119:13: Expectation failed: (result.status → 6) == 0
    2026-09-27T10:26:29.4506340Z RATCHET_NEW_FAILURE CLINotifyProcessIntegrationRegressionTests/testAmpCancelledTurnSettlesWithoutCompletionNotification()
    2026-09-27T10:26:29.4510000Z ##[error]Process completed with exit code 65.
    """)

TEST_FAILED = textwrap.dedent("""\
    2026-09-27T09:28:02.4500070Z ✘ Test testAmbientTaggedCLIListsEveryDeadSocketCandidateOnFailure() recorded an issue at CMUXCLITestAssertions.swift:33:13: Expectation failed: try expression()
    2026-09-27T09:31:30.4047700Z RATCHET_NEW_FAILURE WorkspaceClosePanelFallbackTests/fallbackRefusesToCloseSelectedTabOwnedByAnotherPanel()
    2026-09-27T09:31:30.4083830Z ##[error]Process completed with exit code 65.
    """)

NO_CONSOLE_WARNING = (
    "No logged-in console user on this runner; running in the current bootstrap. "
    "GUI XCTest requires an active console login."
)
GUI_TOKEN_UNAVAILABLE = "Could not take this Mac's gui token for the app-host tests (take-gui exited 1)."
CONSOLE_WRAPPER = ROOT / "scripts/ci/run-in-console-session.sh"


def run_console_wrapper_without_console_user(*command: str, exit_status: int = 65,
                                            capture: bool = False) -> subprocess.CompletedProcess[str]:
    """scripts/ci/run-in-console-session.sh on a runner whose console belongs to root.

    `{launcher}` in the command names a stand-in run-app-host-xcodebuild.sh, and
    `xcodebuild` on PATH is a stand-in too; both print a line without a newline
    and exit `exit_status`. With `capture`, the wrapper runs the way CI's
    app-host steps do, through run-and-capture.sh.
    """
    with tempfile.TemporaryDirectory() as shims:
        stat = Path(shims) / "stat"
        stat.write_text("#!/bin/sh\necho root\n", encoding="utf-8")
        stat.chmod(0o755)
        launcher = Path(shims) / "run-app-host-xcodebuild.sh"
        for tool in (launcher, Path(shims) / "xcodebuild"):
            tool.write_text(f"#!/bin/sh\nprintf 'Testing failed:'\nexit {exit_status}\n", encoding="utf-8")
            tool.chmod(0o755)
        env = {key: value for key, value in os.environ.items()
               if not key.startswith("CMUX_APP_HOST_") and key != "CMUX_CI_FILE_CAPTURE_ACTIVE"}
        env.update(PATH=f"{shims}{os.pathsep}{env.get('PATH', '')}", RUNNER_TEMP=shims)
        args = [arg.replace("{launcher}", str(launcher)) for arg in command]
        if not capture:
            env["CMUX_CI_FILE_CAPTURE_ACTIVE"] = "1"
        return subprocess.run(["/bin/bash", str(CONSOLE_WRAPPER), *args], env=env,
                              capture_output=True, text=True, timeout=60, check=False)


def failure_annotations(stderr: str) -> list[str]:
    """The `::error::` workflow commands a step printed, as its failure annotations read."""
    return [line.removeprefix("::error::") for line in stderr.splitlines() if line.startswith("::error::")]


HOMEBREW_PREFIX_UNWRITABLE = "The following directories are not writable by your user:"
BREW_PROVISION_FAILED = (
    "[cmux-ci machine: brew-provision] tmux is missing on this runner: "
    "Homebrew could not install it; provision tmux on that machine"
)

PARAMETERIZED_TEST_FAILED = (
    "2026-09-27T10:40:00.0000000Z ✘ Test mapsConnectionClosedStartupFailureToRetryableStatus(_:) recorded an issue "
    "with 1 argument diagnostic → \"Connection closed by 192.0.2.1 port 22\" at "
    "SSHForegroundAuthenticationRetryPolicyTests.swift:863:13: Expectation failed\n"
)
DISPLAY_NAME_TEST_FAILED = (
    "2026-09-27T10:40:00.0000000Z ✘ Test \"each change describes itself as the equivalent cmux config command\" "
    "failed after 0.100 seconds with 1 issue.\n"
)
COMPILE_FAILED = (
    "2026-09-27T10:40:00.0000000Z /tmp/cmux-ci/src/cmuxTests/SidebarWidthPolicyTests.swift:672:57: error: "
    "ambiguous use of 'init'\n"
)
STATIC_CHECK_FAILED = "2026-09-27T10:40:00.0000000Z FAILED config-schema (0.03s)\n"
ADMISSION_DECLINED = (
    "2026-09-27T10:40:00.0000000Z macOS admission gate declined: a fast Linux job failed. The product compiled "
    "and was uploaded; re-run failed jobs to collect macOS results anyway.\n"
)
# Run 36553044270's swift-package-tests on cmux14 (glaeda-std-xcode-26.6), as
# the job printed it then (a head branched before the marker), and as
# scripts/select-ci-xcode.sh prints it now.
XCODE_PIN_MISSING_LEGACY = textwrap.dedent("""\
    2026-09-29T12:23:37.0000000Z ##[group]Run set -euo pipefail
    2026-09-29T12:23:37.0000000Z \x1b[36;1mset -euo pipefail\x1b[0m
    2026-09-29T12:23:37.0000000Z ##[endgroup]
    2026-09-29T12:23:37.1000000Z Pinned Xcode developer dir does not exist: /Applications/Xcode_26.3.app/Contents/Developer
    2026-09-29T12:23:37.1000000Z ##[error]Process completed with exit code 1.
    """)
XCODE_PIN_MISSING = (
    "2026-09-29T12:23:37.1000000Z ##[error]Pinned Xcode developer dir does not exist: "
    "/Applications/Xcode_26.3.app/Contents/Developer on runner cmux14-glaeda-1. "
    "[cmux-ci machine: xcode-pin-missing] Installed: Xcode.app=26.3 Xcode_26.6.app=26.6\n"
)
POOL_XCODE_MISSING = (
    "2026-09-29T12:23:37.1000000Z ##[error]This macOS 26 runner has no Xcode 26.6, the version "
    "scripts/ci/xcode-pins.txt pins for its pool. Installed: Xcode_26.3.app=26.3\n"
)
NOISE = textwrap.dedent("""\
    2026-09-27T09:24:56.6949430Z ##[group]Run if [ "$REQUESTED_RUNNER" = ubuntu-24.04 ]; then
    2026-09-27T09:24:56.6949430Z \x1b[36;1m      echo "::error::$REQUESTED_RUNNER resolved outside GitHub-hosted capacity: $RUNNER_CONTEXT_NAME"\x1b[0m
    2026-09-27T09:24:56.6950000Z ##[endgroup]
    2026-09-27T10:26:17.8437740Z Cleaning up orphan processes
    2026-09-27T10:26:17.8437740Z Terminate orphan process: pid (3476) (report_adoption_and_setup_ssh.sh)
    2026-09-27T10:26:17.8437740Z ##[error]Process completed with exit code 1.
    """)

# actions/download-artifact giving up on GitHub's artifact storage in the
# `Download compiled test product` step, trimmed from run 37388244997 attempt 3
# ("macos / CLI product tests"): the retries ran out, then the step's 15
# minutes. The composite's next step and the CLI test after it fail only
# because the product never arrived.
ARTIFACT_DOWNLOAD_RETRIES = textwrap.dedent(f"""\
    2026-10-06T00:36:28.3060000Z ##[group]Run actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131
    2026-10-06T00:36:28.3153000Z with:
    2026-10-06T00:36:28.3153660Z   repository: manaflow-ai/cmux
    2026-10-06T00:36:28.3153790Z   run-id: 37388244997
    2026-10-06T00:36:28.3156860Z ##[endgroup]
    2026-10-06T00:36:28.3944460Z Downloading artifacts by ID
    2026-10-06T00:36:28.7079550Z Found 6 artifact(s)
    2026-10-06T00:36:29.4121430Z Starting download of artifact to: /Users/runner/_work/_temp/app-host-products
    2026-10-06T00:51:18.5102380Z ##[error]Unable to download artifact(s): Unable to download and extract artifact: Artifact download failed after 5 retries.
    2026-10-06T00:51:27.3640370Z ##[error]The action has timed out.
    2026-10-06T00:51:27.3727660Z ##[group]Run python3 - <<'PY'
    2026-10-06T00:51:27.3728060Z {ESC}[36;1mpython3 - <<'PY'{ESC}[0m
    2026-10-06T00:51:27.3736820Z {ESC}[36;1m    # Includes artifact lookup, download/retries, and outer ZIP extraction.{ESC}[0m
    2026-10-06T00:51:27.3819150Z ##[endgroup]
    2026-10-06T00:51:27.4105780Z ##[error]The action has timed out.
    2026-10-06T00:51:39.1700000Z ##[group]Run CMUX_CLI_BIN="$CMUX_CLI_PATH" python3 tests/test_cli_creation_initial_command.py
    2026-10-06T00:51:39.1700100Z {ESC}[36;1mCMUX_CLI_BIN="$CMUX_CLI_PATH" python3 tests/test_cli_creation_initial_command.py{ESC}[0m
    2026-10-06T00:51:39.1700200Z ##[endgroup]
    2026-10-06T00:51:39.2700000Z FAIL: Unable to find cmux CLI binary. Set CMUX_CLI_BIN or run ./scripts/reload.sh --tag <tag> first.
    2026-10-06T00:51:39.2727560Z ##[error]Process completed with exit code 1.
    """)
# Run 37388340030 attempt 2 ("macos / app-host unit tests (changed suites)"):
# the parallel download missed, and actions/download-artifact timed out
# without printing why (also run 37388244997 attempt 2).
ARTIFACT_DOWNLOAD_TIMEOUT = textwrap.dedent(f"""\
    2026-10-06T00:19:56.3111160Z ##[warning]Parallel artifact download missed (TransportError: range 620756992-637534207 failed: parallel download deadline exceeded); using actions/download-artifact.
    2026-10-06T00:19:57.3302640Z ##[group]Run actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131
    2026-10-06T00:19:57.3302900Z with:
    2026-10-06T00:19:57.3303000Z   artifact-ids: 11382231080
    2026-10-06T00:19:57.3303100Z ##[endgroup]
    2026-10-06T00:19:57.4135790Z Downloading artifacts by ID
    2026-10-06T00:19:57.8386510Z Found 5 artifact(s)
    2026-10-06T00:19:58.5069120Z Starting download of artifact to: /Users/runner/_work/_temp/app-host-products
    2026-10-06T00:34:56.3881610Z ##[error]The action has timed out.
    2026-10-06T00:34:56.3937000Z ##[group]Run python3 - <<'PY'
    2026-10-06T00:34:56.3937100Z {ESC}[36;1mpython3 - <<'PY'{ESC}[0m
    2026-10-06T00:34:56.4249310Z ##[endgroup]
    2026-10-06T00:34:56.4492170Z ##[error]The action has timed out.
    """)


def job(job_id: int, name: str, conclusion: str = "failure", step: str = "Run unit tests") -> dict:
    return {"id": job_id, "name": name, "conclusion": conclusion, "runner_name": f"runner-{job_id}",
            "html_url": f"https://github.com/manaflow-ai/cmux/actions/runs/1/job/{job_id}",
            "steps": [{"name": "Set up job", "conclusion": "success"}, {"name": step, "conclusion": conclusion}]}


class SignatureTests(unittest.TestCase):
    def verdict(self, text: str) -> tuple[str, str | None]:
        result = cf.classify_text(text)
        return result["verdict"], result["signature"]

    def test_a_failed_product_restore_is_the_machine(self) -> None:
        self.assertEqual(self.verdict(RESTORE_FAILED), (cf.MACHINE, "product-restore-failed"))

    def test_a_runner_hook_refusal_is_the_machine(self) -> None:
        self.assertEqual(self.verdict(HOOK_REFUSED), (cf.MACHINE, "runner-hook-refused"))

    def test_products_from_two_builds_outweigh_the_test_failures_they_cause(self) -> None:
        verdict, signature = self.verdict(MIXED_PRODUCTS)
        self.assertEqual((verdict, signature), (cf.MACHINE, "mixed-products"))
        self.assertIn("Symbol not found", cf.classify_text(MIXED_PRODUCTS)["evidence"])

    def test_a_gui_token_failure_is_the_machine(self) -> None:
        log = f"##[error]{GUI_TOKEN_UNAVAILABLE}\n"
        self.assertEqual(self.verdict(log), (cf.MACHINE, "gui-token-unavailable"))
        self.assertIn(GUI_TOKEN_UNAVAILABLE, cf.classify_text(log)["evidence"])

    def test_a_gui_token_failure_is_read_from_its_failure_annotation(self) -> None:
        result = cf.classify_text("", [GUI_TOKEN_UNAVAILABLE])
        self.assertEqual((result["verdict"], result["signature"]), (cf.MACHINE, "gui-token-unavailable"))

    def test_a_gui_test_command_failing_without_a_console_user_is_the_machine(self) -> None:
        # Every test of the shard failed because the runner had no GUI session;
        # the wrapper's failure annotation is the only cause (#15395).
        run = run_console_wrapper_without_console_user("{launcher}")
        self.assertEqual(run.returncode, 65)
        self.assertIn(f"::warning::{NO_CONSOLE_WARNING}", run.stderr)
        annotations = failure_annotations(run.stderr)
        self.assertEqual(len(annotations), 1, run.stderr)
        result = cf.classify_text(TEST_FAILED, annotations)
        self.assertEqual((result["verdict"], result["signature"]), (cf.MACHINE, "no-console-user"))
        self.assertIn(annotations[0], result["evidence"])
        log = f"##[warning]{NO_CONSOLE_WARNING}\n{TEST_FAILED}##[error]{annotations[0]}\n"
        self.assertEqual(self.verdict(log), (cf.MACHINE, "no-console-user"))

    def test_the_no_console_user_failure_reaches_the_log_through_run_and_capture(self) -> None:
        # CI's app-host steps run the wrapper under run-and-capture.sh, which
        # streams the capture file to stdout: the line the runner parses.
        run = run_console_wrapper_without_console_user("{launcher}", capture=True)
        self.assertEqual(run.returncode, 65, run.stderr)
        output = run.stdout + run.stderr
        self.assertEqual(len(failure_annotations(output)), 1, output)
        self.assertEqual(self.verdict(output.replace("::error::", "##[error]")), (cf.MACHINE, "no-console-user"))

    def test_a_gui_test_command_passing_without_a_console_user_leaves_no_failure(self) -> None:
        run = run_console_wrapper_without_console_user("{launcher}", exit_status=0)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(f"::warning::{NO_CONSOLE_WARNING}", run.stderr)
        self.assertEqual(failure_annotations(run.stderr), [])

    def test_a_gui_test_command_behind_env_or_bash_is_still_the_gui_command(self) -> None:
        # ci-macos.yml passes CMUX_TAG through env; a step may also start the runner through bash,
        # with options before the script.
        for command in (("env", "CMUX_TAG=x", "{launcher}"), ("bash", "{launcher}"),
                        ("bash", "--", "{launcher}"), ("bash", "-x", "{launcher}")):
            with self.subTest(command=command):
                run = run_console_wrapper_without_console_user(*command)
                self.assertEqual(run.returncode, 65, run.stderr)
                self.assertEqual(len(failure_annotations(run.stderr)), 1, run.stderr)

    def test_another_command_failing_without_a_console_user_keeps_its_plain_exit(self) -> None:
        # Cleanup and CLI tests do not need a GUI session: their failure stays theirs.
        for command, status in ((("sh", "-c", "exit 3"), 3),
                                # A later operand naming a test tool is not the command (sh's $0 here).
                                (("sh", "-c", "exit 3", "xcodebuild"), 3),
                                # ci-macos.yml's CLI product tests call xcodebuild directly, with no GUI session.
                                (("env", "TEST_RUNNER_HOME=/tmp", "xcodebuild", "test-without-building"), 65)):
            with self.subTest(command=command):
                run = run_console_wrapper_without_console_user(*command)
                self.assertEqual(run.returncode, status)
                self.assertEqual(failure_annotations(run.stderr), [])

    def test_a_homebrew_prefix_refusal_is_the_machine(self) -> None:
        log = f"{HOMEBREW_PREFIX_UNWRITABLE}\n  /opt/homebrew/Cellar\n##[error]Process completed with exit code 1.\n"
        self.assertEqual(self.verdict(log), (cf.MACHINE, "homebrew-prefix-unwritable"))
        self.assertIn(HOMEBREW_PREFIX_UNWRITABLE, cf.classify_text(log)["evidence"])

    def test_a_brew_provision_failure_is_the_machine(self) -> None:
        self.assertEqual(self.verdict(f"##[error]{BREW_PROVISION_FAILED}\n"),
                         (cf.MACHINE, "brew-provision-failed"))
        result = cf.classify_text("", [BREW_PROVISION_FAILED])
        self.assertEqual((result["verdict"], result["signature"]), (cf.MACHINE, "brew-provision-failed"))

    def test_a_homebrew_diagnostic_in_a_passing_step_does_not_hide_a_test_failure(self) -> None:
        log = (f"##[group]Run brew install tmux\nwith:\n##[endgroup]\n{HOMEBREW_PREFIX_UNWRITABLE}\n"
               f"##[group]Run swift test\nwith:\n##[endgroup]\n{TEST_FAILED}")
        self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))

    def test_a_homebrew_diagnostic_quoted_by_a_test_does_not_hide_its_failure(self) -> None:
        log = (f'✘ Test reportsBrewError() recorded an issue at BrewTests.swift:12:5: '
               f'Expectation failed: diagnostic → "{BREW_PROVISION_FAILED}"\n'
               "##[error]Process completed with exit code 1.\n")
        self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))

    def test_a_real_test_failure_after_failed_brew_provision_is_still_the_code(self) -> None:
        for diagnostic in (HOMEBREW_PREFIX_UNWRITABLE, BREW_PROVISION_FAILED):
            with self.subTest(diagnostic=diagnostic):
                log = f"##[error]{diagnostic}\n{TEST_FAILED}"
                self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))

    def test_an_ambiguous_console_warning_does_not_outweigh_test_failures(self) -> None:
        log = f"##[warning]{NO_CONSOLE_WARNING}\n{TEST_FAILED}"
        self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))

    def test_a_gui_token_diagnostic_in_assertion_output_is_the_code(self) -> None:
        log = ("✘ Test reportsGUITokenFailure() recorded an issue at GUITokenTests.swift:12:5: "
               f'Expectation failed: diagnostic → "{GUI_TOKEN_UNAVAILABLE}"\n'
               "##[error]Process completed with exit code 1.\n")
        self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))

    def test_an_echoed_gui_token_error_does_not_outweigh_test_failures(self) -> None:
        log = ('##[group]Run "$helper" take-gui --wait 1800\n'
               f'{ESC}[36;1mecho "::error::{GUI_TOKEN_UNAVAILABLE}"{ESC}[0m\n'
               f"##[endgroup]\n{TEST_FAILED}")
        self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))

    def test_a_test_failure_on_a_healthy_runner_is_the_code(self) -> None:
        self.assertEqual(self.verdict(TEST_FAILED), (cf.CODE, "swift-testing-issue"))
        self.assertEqual(self.verdict(PARAMETERIZED_TEST_FAILED), (cf.CODE, "swift-testing-issue"))
        self.assertEqual(self.verdict(DISPLAY_NAME_TEST_FAILED), (cf.CODE, "swift-testing-issue"))
        self.assertEqual(self.verdict(COMPILE_FAILED), (cf.CODE, "compile-error"))
        self.assertEqual(self.verdict(STATIC_CHECK_FAILED), (cf.CODE, "static-check-failed"))

    def test_a_missing_pinned_xcode_is_the_machine(self) -> None:
        for log in (XCODE_PIN_MISSING, XCODE_PIN_MISSING_LEGACY, POOL_XCODE_MISSING):
            with self.subTest(log=log[:80]):
                self.assertEqual(self.verdict(log), (cf.MACHINE, "xcode-pin-missing"))
        # Only every failed job being machine re-runs the run; this one does.
        jobs = cf.classify_jobs([job(7, "macos / swift-package-tests", step="Select Xcode")],
                                {7: (XCODE_PIN_MISSING_LEGACY, [])})
        self.assertTrue(cf.all_machine(jobs))

    def test_a_forks_missing_pool_xcode_warning_is_not_the_machine(self) -> None:
        # A fork's own CI warns and falls back; that warning is not where it failed.
        warned = POOL_XCODE_MISSING.replace("##[error]", "##[warning]") + COMPILE_FAILED + \
            "2026-09-29T12:30:00.0000000Z ##[error]Process completed with exit code 65.\n"
        self.assertEqual(self.verdict(warned), (cf.CODE, "compile-error"))

    def test_a_signature_in_an_echoed_script_or_cleanup_noise_does_not_count(self) -> None:
        self.assertEqual(self.verdict(NOISE), (cf.UNKNOWN, None))
        restore_ok = RESTORE_FAILED.replace('"outcome": "failure"', '"outcome": "success"')
        self.assertEqual(self.verdict(restore_ok), (cf.UNKNOWN, None))

    def test_a_lost_runner_is_read_from_its_annotation(self) -> None:
        annotation = "The self-hosted runner: cmux7s-mac-mini-glaeda-4 lost communication with the server."
        result = cf.classify_text("", [annotation])
        self.assertEqual((result["verdict"], result["signature"]), (cf.MACHINE, "runner-lost"))

    def test_a_machine_line_in_a_step_that_passed_does_not_count(self) -> None:
        # A cache save warns about the disk; the job failed on a test.
        log = textwrap.dedent(f"""\
            2026-09-27T10:00:00.0Z ##[group]Run swift test
            2026-09-27T10:00:00.0Z {ESC}[36;1mswift test{ESC}[0m
            2026-09-27T10:00:00.0Z ##[endgroup]
            2026-09-27T10:00:01.0Z ✘ Test parsesConfig() recorded an issue at ConfigTests.swift:12:5: Expectation failed
            2026-09-27T10:00:01.0Z ##[error]Process completed with exit code 1.
            2026-09-27T10:00:02.0Z ##[group]Run actions/cache/save@v4
            2026-09-27T10:00:02.0Z with:
            2026-09-27T10:00:02.0Z   path: .build
            2026-09-27T10:00:02.0Z ##[endgroup]
            2026-09-27T10:00:03.0Z Warning: Failed to save: No space left on device
            """)
        self.assertEqual(self.verdict(log), (cf.CODE, "swift-testing-issue"))
        gui_token_noise = log.replace("Warning: Failed to save: No space left on device", GUI_TOKEN_UNAVAILABLE)
        self.assertEqual(self.verdict(gui_token_noise), (cf.CODE, "swift-testing-issue"))

    def test_a_group_a_step_titles_run_keeps_its_output(self) -> None:
        log = textwrap.dedent("""\
            2026-09-27T10:00:00.0Z ##[group]Run agent-chat unit tests
            2026-09-27T10:00:00.0Z FAIL: test_renders_reply (__main__.ChatTests.test_renders_reply)
            2026-09-27T10:00:00.0Z ##[endgroup]
            2026-09-27T10:00:01.0Z ##[error]Process completed with exit code 1.
            """)
        self.assertEqual(self.verdict(log), (cf.CODE, "unittest-failure"))

    def test_github_artifact_storage_failing_the_product_download_is_the_machine(self) -> None:
        # Run 37388244997 attempt 3: was "unknown; failed step: Download compiled test product".
        result = cf.classify_text(ARTIFACT_DOWNLOAD_RETRIES)
        self.assertEqual((result["verdict"], result["signature"]), (cf.MACHINE, "artifact-download-failed"))
        self.assertIn("Artifact download failed after 5 retries", result["evidence"])
        # Attempt 2 of both runs: only the timeout.
        self.assertEqual(self.verdict(ARTIFACT_DOWNLOAD_TIMEOUT), (cf.MACHINE, "artifact-download-timeout"))

    def test_a_timeout_outside_the_artifact_download_is_not_the_machine(self) -> None:
        # A test step that hangs past its timeout may be the PR's.
        log = textwrap.dedent(f"""\
            2026-10-06T00:40:00.0Z ##[group]Run scripts/ci/run-app-host-unit-batches.sh
            2026-10-06T00:40:00.0Z {ESC}[36;1mscripts/ci/run-app-host-unit-batches.sh{ESC}[0m
            2026-10-06T00:40:00.0Z ##[endgroup]
            2026-10-06T00:55:00.0Z ##[error]The action has timed out.
            """)
        self.assertEqual(self.verdict(log), (cf.UNKNOWN, None))
        # Nor a download step whose timeout line is not an error.
        passed = ARTIFACT_DOWNLOAD_TIMEOUT.replace("##[error]The action has timed out.", "The action has timed out.")
        self.assertEqual(self.verdict(passed), (cf.UNKNOWN, None))

    def test_a_real_test_failure_after_a_failed_product_download_is_still_the_code(self) -> None:
        later = textwrap.dedent(f"""\
            2026-10-06T00:52:00.0Z ##[group]Run swift test
            2026-10-06T00:52:00.0Z {ESC}[36;1mswift test{ESC}[0m
            2026-10-06T00:52:00.0Z ##[endgroup]
            2026-10-06T00:52:01.0Z ✘ Test parsesConfig() recorded an issue at ConfigTests.swift:12:5: Expectation failed
            2026-10-06T00:52:01.0Z ##[error]Process completed with exit code 1.
            """)
        for download in (ARTIFACT_DOWNLOAD_RETRIES, ARTIFACT_DOWNLOAD_TIMEOUT):
            with self.subTest(download=download[:40]):
                self.assertEqual(self.verdict(download + later), (cf.CODE, "swift-testing-issue"))
        # A runner that went away still outweighs the test, as before.
        result = cf.classify_text(ARTIFACT_DOWNLOAD_TIMEOUT + later, ["The runner has received a shutdown signal."])
        self.assertEqual((result["verdict"], result["signature"]), (cf.MACHINE, "runner-lost"))

    def test_a_failed_product_download_reruns_the_job(self) -> None:
        jobs = cf.classify_jobs([job(1, "macos / CLI product tests", step="Download compiled test product"),
                                 job(2, "macos / app-host unit tests (changed suites)",
                                     step="Download compiled app-host test product")],
                                {1: (ARTIFACT_DOWNLOAD_RETRIES, []), 2: (ARTIFACT_DOWNLOAD_TIMEOUT, [])})
        self.assertEqual([j["verdict"] for j in jobs], [cf.MACHINE, cf.MACHINE])
        self.assertTrue(cf.all_machine(jobs))

    def test_every_signature_has_a_verdict_and_a_reason(self) -> None:
        names = [s.name for s in cf.SIGNATURES]
        self.assertEqual(len(names), len(set(names)))
        for signature in cf.SIGNATURES:
            self.assertIn(signature.verdict, {cf.MACHINE, cf.CODE, cf.DERIVED})
            self.assertTrue(signature.why)


class RunTests(unittest.TestCase):
    JOBS = [
        job(1, "macos / app-host unit tests (2/7)"),
        job(2, "macos / swift-package-tests"),
        job(3, "macos / app-host unit tests (1/7)"),
        job(4, "macos / macOS compile admission"),
        job(5, "macos / release-build", conclusion="cancelled"),
        job(6, "macos / macOS status"),
        job(7, "ci-status"),
        job(8, "guards / workflow-guard-tests / preflight", step="Validate embedded cmux.json schema generation"),
        job(9, "macos / cli-product-tests", conclusion="success"),
    ]
    TEXTS = {1: (RESTORE_FAILED, []), 2: (HOOK_REFUSED, []), 3: (TEST_FAILED, []),
             4: (ADMISSION_DECLINED, []), 8: ("no signature here", [])}

    def test_gates_derived_and_cancelled_jobs_are_left_out(self) -> None:
        jobs = cf.classify_jobs(self.JOBS, self.TEXTS)
        self.assertEqual({j["id"]: j["verdict"] for j in jobs},
                         {1: cf.MACHINE, 2: cf.MACHINE, 3: cf.CODE, 8: cf.UNKNOWN})
        unknown = next(j for j in jobs if j["id"] == 8)
        self.assertIn("Validate embedded cmux.json schema generation", unknown["why"])
        self.assertFalse(cf.all_machine(jobs))

    def test_only_machine_failures_are_all_machine(self) -> None:
        jobs = cf.classify_jobs(self.JOBS[:2] + self.JOBS[4:7], self.TEXTS)
        self.assertTrue(cf.all_machine(jobs))
        self.assertFalse(cf.all_machine([]))


class RerunDecisionTests(unittest.TestCase):
    def report(self, verdicts: list[str], attempt: int = 1, conclusion: str = "failure") -> dict:
        jobs = [{"name": f"job {i}", "verdict": v} for i, v in enumerate(verdicts)]
        return {"run_id": 42, "attempt": attempt, "head_sha": "a" * 40, "conclusion": conclusion, "jobs": jobs}

    LATEST = {"run_attempt": 1, "status": "completed"}

    def test_every_failure_on_the_machine_reruns(self) -> None:
        rerun, line = cf.rerun_decision(self.report([cf.MACHINE, cf.MACHINE]), self.LATEST)
        self.assertTrue(rerun)
        self.assertIn("attempt 2", line)

    def test_a_gui_token_failure_does_not_block_other_machine_retries(self) -> None:
        report = self.report([])
        report["jobs"] = cf.classify_jobs(
            [job(1, "macos / app-host unit tests (2/7)"), job(2, "macos / swift-package-tests")],
            {1: (f"##[error]{GUI_TOKEN_UNAVAILABLE}\n", []), 2: (HOOK_REFUSED, [])},
        )
        self.assertTrue(cf.rerun_decision(report, self.LATEST)[0])

    def test_failed_brew_provision_does_not_block_other_machine_retries(self) -> None:
        report = self.report([])
        report["jobs"] = cf.classify_jobs(
            [job(1, "macos / UI tests", step="Install tmux"), job(2, "macos / swift-package-tests")],
            {1: (f"##[error]{BREW_PROVISION_FAILED}\n", []), 2: (HOOK_REFUSED, [])},
        )
        self.assertTrue(cf.rerun_decision(report, self.LATEST)[0])

    def test_one_code_or_unknown_failure_keeps_the_run_red(self) -> None:
        for other in (cf.CODE, cf.UNKNOWN):
            rerun, line = cf.rerun_decision(self.report([cf.MACHINE, other]), self.LATEST)
            self.assertFalse(rerun)
            self.assertIn("`job 1`", line)

    def test_an_automatic_re_run_on_blacksmith_is_not_re_run_again(self) -> None:
        # The bot's attempt 3 went to Blacksmith; nothing a comment says can restart it.
        rerun, line = cf.rerun_decision(self.report([cf.MACHINE], attempt=3),
                                        {"run_attempt": 3, "status": "completed",
                                         "triggering_actor": {"login": cf.BOT}})
        self.assertFalse(rerun)
        self.assertIn("attempt 3", line)

    def test_an_automatic_attempt_2_a_mini_failed_goes_to_blacksmith_once(self) -> None:
        # The bot's attempt 2 goes back to the minis; an online but broken one (a full
        # disk, a failed product restore) may fail it again. Its re-run, attempt 3,
        # takes Blacksmith, which ends the chain.
        rerun, line = cf.rerun_decision(self.report([cf.MACHINE], attempt=2),
                                        {"run_attempt": 2, "status": "completed",
                                         "triggering_actor": {"login": cf.BOT}})
        self.assertTrue(rerun)
        self.assertIn("attempt 3", line)

    def test_a_persons_re_run_that_a_mini_failed_goes_to_blacksmith_once(self) -> None:
        # A person's re-run follows a code failure back to the minis; a machine
        # failure there is re-run by the bot, whose re-run takes Blacksmith.
        rerun, _ = cf.rerun_decision(self.report([cf.MACHINE], attempt=2),
                                     {"run_attempt": 2, "status": "completed",
                                      "triggering_actor": {"login": "teamleaderleo"}})
        self.assertTrue(rerun)

    def test_a_cancelled_run_is_reported_not_rerun(self) -> None:
        # owned_pool_rescue cancels a stuck run before its own full re-run.
        self.assertFalse(cf.rerun_decision(self.report([cf.MACHINE], conclusion="cancelled"), self.LATEST)[0])

    def test_a_run_someone_else_reran_is_left_alone(self) -> None:
        for latest in ({"run_attempt": 2, "status": "completed", "triggering_actor": {"login": cf.BOT}},
                       {"run_attempt": 1, "status": "in_progress"}):
            self.assertFalse(cf.rerun_decision(self.report([cf.MACHINE]), latest)[0])

    def test_gates_alone_do_not_rerun(self) -> None:
        self.assertFalse(cf.rerun_decision(self.report([]), self.LATEST)[0])


os.environ["PR_STATUS_SETTLE_SECONDS"] = "0"  # no wait between a status write and its re-check


class FakeGitHub:
    repo = "manaflow-ai/cmux"

    def __init__(self, *, head: str = "a" * 40, state: str = "open", comments: list[dict] | None = None,
                 latest: dict | None = None, merged: bool = False, files: list[str] | None = None,
                 main_issue: dict | None = None, main_comments: list[dict] | None = None,
                 files_error: bool = False, closed: list[dict] | None = None,
                 main_runs: list[dict] | None = None, main_runs_error: bool = False, seen: dict | None = None,
                 check_runs: list[dict] | None = None, statuses: list[dict] | None = None):
        self.head, self.state, self.merged = head, state, merged
        # The head's check runs and commit statuses: green (none) unless a test says otherwise.
        self.check_runs, self.statuses = check_runs or [], statuses or []
        self._comments = comments or []
        self.latest = latest or {"run_attempt": 1, "status": "completed"}
        self.files = files or []
        self.main_issue, self.main_comments = main_issue, main_comments or []
        self.files_error, self.closed = files_error, closed or []
        # main's full-suite runs, newest first: green unless a test says otherwise.
        self.main_runs = [main_run("success")] if main_runs is None else main_runs
        self.main_runs_error = main_runs_error
        self.seen = seen if seen is not None else {"number": cf.SEEN_ISSUE, "body": "closed report",
                                                    "user": {"login": cf.BOT}}
        self.calls: list[tuple[str, str]] = []
        self.reads: list[str] = []

    def pull(self, number: int) -> dict:
        return {"number": number, "state": self.state, "head": {"sha": self.head},
                "merged_at": "2026-10-05T02:20:16Z" if self.merged else None}

    def get(self, path: str) -> object:
        self.reads.append(path)
        if "/files?" in path and self.files_error:
            raise RuntimeError(f"GET {path}: HTTP 502 Bad Gateway")
        if "pulls?state=open&head=" in path:
            return []
        if "pulls?state=closed" in path:
            return self.closed
        if "/files?" in path:
            return [{"filename": name} for name in self.files] if "page=1" in path else []
        if "labels=main-full-suite-failure" in path:
            return [self.main_issue] if self.main_issue else []
        if "/comments?" in path:
            return self.main_comments
        if path == f"repos/{self.repo}/actions/workflows/ci.yml/runs?branch=main&event=workflow_dispatch" \
                   "&status=completed&per_page=20":
            if self.main_runs_error:
                raise RuntimeError(f"GET {path}: HTTP 502 Bad Gateway")
            return {"workflow_runs": self.main_runs}
        if path == f"repos/{self.repo}/issues/{cf.SEEN_ISSUE}":
            return self.seen
        if f"/commits/{self.head}/check-runs?" in path:
            return {"check_runs": self.check_runs if path.endswith("page=1") else []}
        if f"/commits/{self.head}/status?" in path:
            return {"statuses": self.statuses}
        raise AssertionError(f"unexpected read {path}")

    def comments(self, number: int) -> list[dict]:
        return self._comments

    def run(self, run_id: int) -> dict:
        return self.latest

    def request(self, method: str, path: str, body: object = None) -> dict:
        self.calls.append((method, path))
        # The PR's comments as GitHub would keep them, so a re-read after a write sees it.
        if method == "POST" and path.endswith("/issues/7/comments"):
            self._comments = [*self._comments, bot_comment(body["body"], 1000 + len(self.calls))]  # type: ignore[index]
        elif method == "PATCH" and "/issues/comments/" in path:
            cid = int(path.rsplit("/", 1)[1])
            self._comments = [dict(c, body=body["body"]) if c["id"] == cid else c  # type: ignore[index]
                              for c in self._comments]
        elif method == "DELETE" and "/issues/comments/" in path:
            cid = int(path.rsplit("/", 1)[1])
            self._comments = [c for c in self._comments if c["id"] != cid]
        return {}


def main_run(conclusion: str, created: str = "2026-10-06T00:19:43Z") -> dict:
    return {"id": 37393414697, "event": "workflow_dispatch", "head_branch": "main",
            "path": ".github/workflows/ci.yml", "status": "completed", "conclusion": conclusion,
            "created_at": created, "html_url": "https://github.com/manaflow-ai/cmux/actions/runs/37393414697"}


def attribution(entry: str) -> str:
    """The attribution line of the status comment a dry-run write would post."""
    return cf.pr_status.own_text(entry.split("\n", 1)[1], "attribution")


def bot_comment(body: str, comment_id: int = 99, login: str = cf.BOT) -> dict:
    return {"id": comment_id, "body": body, "user": {"login": login}}


class ActTests(unittest.TestCase):
    RUN = {"id": 42, "head_sha": "a" * 40, "pull_requests": [
        {"number": 7, "base": {"repo": {"url": "https://api.github.com/repos/manaflow-ai/cmux"}}}]}

    def report(self, verdicts: list[str], conclusion: str = "failure") -> dict:
        jobs = [{"name": f"job {i}", "verdict": v, "why": "because", "evidence": "line `x`", "url": None,
                 "runner": "cmux7s-mac-mini-glaeda-4"} for i, v in enumerate(verdicts)]
        return {"run_id": 42, "attempt": 1, "head_sha": "a" * 40, "run_url": "https://run",
                "conclusion": conclusion, "jobs": jobs}

    def act(self, gh: FakeGitHub, report: dict) -> dict:
        return cf.act(gh, cf.Writer(gh, dry_run=False), self.RUN, report)  # type: ignore[arg-type]

    def test_machine_failures_rerun_quietly(self) -> None:
        gh = FakeGitHub()
        result = self.act(gh, self.report([cf.MACHINE]))
        self.assertTrue(result["rerun"])
        # The bot's re-run may emit no workflow_run event, so it starts the
        # UI test dispatch for attempt 2 itself (ci-ui-tests.yml). The author has nothing
        # to do, so no new comment notifies them.
        self.assertEqual(gh.calls, [("POST", "repos/manaflow-ai/cmux/actions/runs/42/rerun-failed-jobs"),
                                    ("POST", "repos/manaflow-ai/cmux/actions/workflows/ci-ui-tests.yml/dispatches")])
        # An earlier report on the PR is still brought up to date.
        gh = FakeGitHub(comments=[bot_comment(cf.MARKER + "\nred")])
        self.act(gh, self.report([cf.MACHINE]))
        self.assertEqual(gh.calls[-1], ("PATCH", "repos/manaflow-ai/cmux/issues/comments/99"))

    def test_machine_failures_that_cannot_rerun_still_comment(self) -> None:
        gh = FakeGitHub(latest={"run_attempt": 3, "status": "completed"})
        self.assertFalse(self.act(gh, self.report([cf.MACHINE]))["rerun"])
        self.assertEqual(gh.calls, [("POST", "repos/manaflow-ai/cmux/issues/7/comments")])

    def test_the_bots_comment_is_edited_and_a_lookalike_is_ignored(self) -> None:
        body = cf.render_comment(self.report([cf.CODE]), "line")
        gh = FakeGitHub(comments=[bot_comment(body, 5, login="someone"), bot_comment(body)])
        self.act(gh, self.report([cf.CODE]))
        self.assertEqual(gh.calls, [("PATCH", "repos/manaflow-ai/cmux/issues/comments/99")])

    def test_a_stale_head_or_a_closed_pr_gets_nothing(self) -> None:
        for gh in (FakeGitHub(head="b" * 40), FakeGitHub(state="closed")):
            self.assertFalse(self.act(gh, self.report([cf.MACHINE]))["rerun"])
            self.assertEqual(gh.calls, [])

    def test_green_only_updates_a_comment_that_exists(self) -> None:
        green = self.report([], conclusion="success")
        gh = FakeGitHub()
        self.act(gh, green)
        self.assertEqual(gh.calls, [])
        gh = FakeGitHub(comments=[bot_comment(cf.MARKER + "\nred")])
        self.act(gh, green)
        self.assertEqual(gh.calls, [("PATCH", "repos/manaflow-ai/cmux/issues/comments/99")])

    def test_green_ci_with_another_red_check_on_the_head_is_not_passes(self) -> None:
        # #50275: a green ci.yml run on 800f012d13 was reported "CI passes" while the head's
        # cmux-next/compile was red six times. Every check run and status on the head counts.
        red = [{"name": "Attribute", "status": "in_progress", "conclusion": None},
               {"name": "build", "status": "completed", "conclusion": "success"}]
        gh = FakeGitHub(comments=[bot_comment(cf.MARKER + "\nred")], check_runs=red,
                        statuses=[{"context": "cmux-next/compile", "state": "failure"},
                                  {"context": "cmux-next/compile", "state": "success"}])
        self.act(gh, self.report([], conclusion="success"))
        body = gh._comments[0]["body"]
        self.assertNotIn("CI passes", body)
        self.assertIn("**Other checks red:**", body)
        self.assertIn("`cmux-next/compile`", body)
        self.assertIn("state=failed", body)

    def test_green_ci_with_another_check_running_is_not_verified(self) -> None:
        gh = FakeGitHub(comments=[bot_comment(cf.MARKER + "\nred")],
                        check_runs=[{"name": "cmux-next / compile", "status": "in_progress", "conclusion": None}])
        self.act(gh, self.report([], conclusion="success"))
        body = gh._comments[0]["body"]
        self.assertNotIn("CI passes", body)
        self.assertIn("still running", body)

    def test_green_ci_with_every_check_green_passes(self) -> None:
        gh = FakeGitHub(comments=[bot_comment(cf.MARKER + "\nred")],
                        check_runs=[{"name": "build", "status": "completed", "conclusion": "skipped"}],
                        statuses=[{"context": "cmux-next/compile", "state": "success"}])
        self.act(gh, self.report([], conclusion="success"))
        self.assertIn("CI passes on", gh._comments[0]["body"])

    def test_a_superseded_cancelled_run_says_nothing(self) -> None:
        gh = FakeGitHub()
        self.act(gh, self.report([], conclusion="cancelled"))
        self.assertEqual(gh.calls, [])

    def test_log_text_cannot_break_out_of_the_comment(self) -> None:
        report = self.report([cf.MACHINE])
        report["jobs"][0]["evidence"] = "```\n# injected"
        self.assertIn("````", cf.render_comment(report, "line"))


# Run 37254190713 (#17074 at abae4be97b), job 111591382576 "macos / app-host
# unit tests (changed suites)", trimmed: its own test files failed, among
# app-host noise. Two lines carry the zero-width space Swift Testing prints.
PR_17074_LOG = textwrap.dedent("""\
    2026-10-05T02:30:00.0000000Z ##[group]Run scripts/ci/run-app-host-unit-batches.sh
    2026-10-05T02:30:00.0000000Z \x1b[36;1mscripts/ci/run-app-host-unit-batches.sh\x1b[0m
    2026-10-05T02:30:00.0000000Z ##[endgroup]
    2026-10-05T02:33:24.8768510Z Test Case '-[cmuxTests.CLINotifyProcessIntegrationRegressionTests testSSHPTYAttachUnknownFlagStaysFatal]' started.
    2026-10-05T02:33:24.8769270Z Test Case '-[cmuxTests.CLINotifyProcessIntegrationRegressionTests testSSHPTYAttachUnknownFlagStaysFatal]' passed (0.039 seconds).
    2026-10-05T02:34:00.0000000Z 2026-10-04 19:34:00.000000-0700 cmux DEV[43530:62173076] [ProcessSuspension] error: Error Domain=RBSServiceErrorDomain Code=1 "(originator doesn't have entitlement com.apple.runningboard.assertions.webkit)"
    2026-10-05T02:34:00.1000000Z error: Error Domain=NSCocoaErrorDomain Code=4097 "connection to service named com.apple.linkd.autoShortcut"
    2026-10-05T02:34:00.2000000Z error: <dictionary: 0x1f2c3a4b5> { count = 1 }
    2026-10-05T02:34:00.3000000Z error: UpdateFailed
    2026-10-05T02:35:15.9500540Z \u200b◇ Test "Opening the Ports tab requests discovery once; closed Ports and collapsed machines do not scan" started.
    2026-10-05T02:35:15.9501390Z ✘ Test "Opening the Ports tab requests discovery once; closed Ports and collapsed machines do not scan" recorded an issue at CloudPortsVPNAffordanceTests.swift:285:9: Expectation failed: (requested → [opened, closed, collapsed]) == ([.cloud("opened")] → [opened])
    2026-10-05T02:35:15.9502030Z ± inserted [closed, collapsed]
    2026-10-05T02:35:15.9502430Z ✘ Test "Opening the Ports tab requests discovery once; closed Ports and collapsed machines do not scan" failed after 0.012 seconds with 1 issue.
    2026-10-05T02:35:15.9505320Z ✘ Suite "Cloud sidebar Ports status controls" failed after 0.142 seconds with 1 issue.
    2026-10-05T02:35:46.2227920Z \u200b✘ Test "Cloud/Beta gating keeps both bottom actions present but disabled" recorded an issue at DeviceDiscoverabilityGatingTests.swift:20:9: Expectation failed: (section.discoveryControl.title → "Discover other Macs") == "Discover other devices"
    2026-10-05T02:35:46.2228550Z ✘ Test "Cloud/Beta gating keeps both bottom actions present but disabled" failed after 0.001 seconds with 1 issue.
    2026-10-05T02:35:46.2228890Z ✘ Suite DeviceDiscoverabilityGatingTests failed after 0.001 seconds with 1 issue.
    2026-10-05T02:37:32.1292550Z ✘ Test run with 2073 tests in 175 suites failed after 182.810 seconds with 2 issues.
    2026-10-05T02:37:37.1509310Z Failing tests:
    2026-10-05T02:37:37.1509460Z \tCloudPortsVPNAffordanceTests.openedPortsDemand()
    2026-10-05T02:37:37.1509710Z \tDeviceDiscoverabilityGatingTests.unavailableDevicesKeepGatedControls()
    2026-10-05T02:37:37.1509940Z ** TEST EXECUTE FAILED **
    2026-10-05T02:37:42.2893230Z RATCHET_NEW_FAILURE CloudPortsVPNAffordanceTests/openedPortsDemand()
    2026-10-05T02:37:42.2893580Z RATCHET_NEW_FAILURE DeviceDiscoverabilityGatingTests/unavailableDevicesKeepGatedControls()
    2026-10-05T02:37:42.2936340Z ##[error]Process completed with exit code 65.
    """)
PR_17074_FILES = ["Sources/Cloud/CloudPortsDiscoveryDemand.swift", "cmuxTests/CloudPortsVPNAffordanceTests.swift",
                  "cmuxTests/DeviceDiscoverabilityGatingTests.swift", "cmuxTests/CloudSidebarPolishTests.swift"]

# Run 37301425463 (#17232 at b5691441b0), job 111735129083 "macos / macOS
# compile admission", trimmed: the one real error sat under 411 cache warnings
# and 45 cache errors.
PR_17232_LOG = (
    "2026-10-05T11:15:00.0000000Z ##[group]Run scripts/ci/run-xcodebuild-with-diagnostics.sh build-for-testing\n"
    "2026-10-05T11:15:00.0000000Z \x1b[36;1mscripts/ci/run-xcodebuild-with-diagnostics.sh build-for-testing\x1b[0m\n"
    "2026-10-05T11:15:00.0000000Z ##[endgroup]\n"
    + "2026-10-05T11:15:39.6216300Z warning: CAS error: read-only cache client\n" * 411
    + "2026-10-05T11:15:39.7000000Z error: read-only cache client\n" * 3
    + "2026-10-05T11:15:40.0000000Z error: failed to update cache: cache poisoned\n" * 45
    + textwrap.dedent("""\
    2026-10-05T11:16:38.8339440Z /tmp/cmux-ci/src/Sources/TerminalController.swift:119:16: note: static property declared here
    2026-10-05T11:16:38.8340200Z /tmp/cmux-ci/src/Sources/AppDelegate.swift:20553:39: error: cannot find type 'UpdateRelaunchBlockers' in scope
    2026-10-05T11:16:38.8340570Z     func updaterRelaunchBlockers() -> UpdateRelaunchBlockers {
    2026-10-05T11:16:38.8341110Z /tmp/cmux-ci/src/Sources/AppDelegate.swift:20588:10: error: cannot find type 'UpdateRelaunchBlockers' in scope
    2026-10-05T11:16:38.8342050Z /tmp/cmux-ci/src/Sources/AppDelegate.swift:2028:87: warning: 'activateIgnoringOtherApps' was deprecated in macOS 14.0
    2026-10-05T11:16:38.8407140Z /tmp/cmux-ci/src/Sources/AppDelegate.swift:20589:24: error: cannot find 'UpdateRelaunchBlockers' in scope
    2026-10-05T11:16:43.4671470Z ** TEST BUILD FAILED **
    2026-10-05T11:16:43.4671900Z \tSwiftCompile normal arm64 Compiling\\ AppDelegate.swift /tmp/cmux-ci/src/Sources/AppDelegate.swift (in target 'cmux' from project 'cmux')
    2026-10-05T11:16:43.9931880Z ##[error]Process completed with exit code 65.
    """))

# XCTest, a crash, the warning budget and the CLI help contract, as their scripts print them.
OTHER_FAILURES_LOG = textwrap.dedent("""\
    2026-10-05T13:00:00.0000000Z /Users/cmux/actions-runner/_work/cmux/cmux/cmuxTests/WorkspaceTabTests.swift:88: error: -[cmuxTests.WorkspaceTabTests testCloseKeepsSelection] : XCTAssertEqual failed: ("1") is not equal to ("2")
    2026-10-05T13:00:00.1000000Z Test Case '-[cmuxTests.WorkspaceTabTests testCloseKeepsSelection]' failed (0.120 seconds).
    2026-10-05T13:00:00.2000000Z Test Case '-[cmuxTests.SidebarDropTests testDropReorders]' failed (0.050 seconds).
    2026-10-05T13:08:10.7508640Z objc[68679]: Cannot form weak reference to instance (0xaacbf7c00) of class NSKVONotifying_NSWindow. It is possible that this object was over-released, or is in the process of deallocation.
    2026-10-05T13:08:10.7509000Z *** Program crashed: Aborted at 0x000000018eaf2b10 ***
    2026-10-05T13:09:00.0000000Z Swift warning budget exceeded.
    2026-10-05T13:09:00.0000000Z
    2026-10-05T13:09:00.0000000Z +1 Sources/Panels/BrowserPanel.swift: variable 'x' was never mutated; consider changing to 'let' constant
    2026-10-05T13:09:00.0000000Z    actual=1 budget=0
    2026-10-05T13:09:00.0000000Z Fix the new warnings or refresh the budget only when accepting known debt.
    2026-10-05T13:10:00.0000000Z FAIL: CLI help contract probes failed
    2026-10-05T13:10:00.0000000Z
    2026-10-05T13:10:00.0000000Z cmux settings --help: stale literal target usage still present
    2026-10-05T13:10:00.0000000Z stdout='Usage: cmux settings [open|path|docs|target]'
    2026-10-05T13:10:00.0000000Z ##[error]Process completed with exit code 1.
    """)


def red_report(log: str, name: str = "macos / app-host unit tests (changed suites)") -> dict:
    jobs = cf.classify_jobs([job(1, name)], {1: (log, [])})
    return {"run_id": 37254190713, "attempt": 1, "head_sha": "a" * 40, "run_url": "https://run",
            "conclusion": "failure", "jobs": jobs, "macos_ran": True}


def main_issue(failures: list[dict], number: int = 17300) -> tuple[dict, list[dict]]:
    """main_full_suite.py's open issue, its latest comment carrying the red run's failures."""
    import main_full_suite

    run = {"id": 9, "head_sha": "c" * 40, "html_url": "https://run/9"}
    body = main_full_suite.failure_body(run, [], "", failures)
    return ({"number": number, "html_url": f"https://github.com/manaflow-ai/cmux/issues/{number}", "comments": 1,
             "body": "Full-suite CI on `main` failed at older", "user": {"login": cf.BOT}},
            [{"body": body, "user": {"login": cf.BOT}}])


class ExtractTests(unittest.TestCase):
    def test_own_test_failures_come_with_file_line_and_name(self) -> None:
        found = cf.extract_failures(PR_17074_LOG)
        self.assertEqual([(f["kind"], cf.where(f)) for f in found],
                         [("test", "CloudPortsVPNAffordanceTests.swift:285"),
                          ("test", "DeviceDiscoverabilityGatingTests.swift:20")])
        self.assertEqual(found[1]["test"], "Cloud/Beta gating keeps both bottom actions present but disabled")
        self.assertIn('"Discover other Macs"', found[1]["message"])

    def test_a_compile_error_under_cache_noise_is_found(self) -> None:
        found = cf.extract_failures(PR_17232_LOG)
        self.assertEqual([(f["kind"], f["file"], f["line"]) for f in found],
                         [("compile", "Sources/AppDelegate.swift", 20553), ("compile", "Sources/AppDelegate.swift", 20588),
                          ("compile", "Sources/AppDelegate.swift", 20589)])
        self.assertEqual(found[0]["message"], "cannot find type 'UpdateRelaunchBlockers' in scope")
        # The job's evidence line is the compile error too, not the cache noise.
        self.assertEqual(cf.classify_text(PR_17232_LOG)["signature"], "compile-error")

    def test_xctest_crash_warning_budget_and_cli_contract(self) -> None:
        found = cf.extract_failures(OTHER_FAILURES_LOG)
        self.assertEqual([(f["kind"], cf.where(f), f["test"]) for f in found], [
            ("test", "WorkspaceTabTests.swift:88", "WorkspaceTabTests.testCloseKeepsSelection"),
            # No issue line: the suite names its file, for ownership.
            ("test", "SidebarDropTests.swift", "SidebarDropTests.testDropReorders"),
            ("crash", "", ""), ("crash", "", ""),
            ("warning", "BrowserPanel.swift", ""),
            ("cli-contract", "", ""),
        ])
        self.assertIn("NSKVONotifying_NSWindow", found[2]["message"])
        self.assertEqual(found[3]["message"], "Aborted")
        self.assertEqual(found[5]["message"], "cmux settings --help: stale literal target usage still present")

    def test_failures_outside_failed_steps_and_in_echoed_scripts_do_not_count(self) -> None:
        log = textwrap.dedent(f"""\
            2026-10-05T10:00:00.0Z ##[group]Run swift test
            2026-10-05T10:00:00.0Z {ESC}[36;1mecho "Sources/X.swift:1:1: error: spelled in a script"{ESC}[0m
            2026-10-05T10:00:00.0Z ##[endgroup]
            2026-10-05T10:00:01.0Z ✘ Test retried() recorded an issue at RetryTests.swift:3:1: passed on retry
            2026-10-05T10:00:02.0Z ##[group]Run guards
            2026-10-05T10:00:02.0Z {ESC}[36;1mguards{ESC}[0m
            2026-10-05T10:00:02.0Z ##[endgroup]
            2026-10-05T10:00:03.0Z ✘ Test real() recorded an issue at RealTests.swift:9:1: Expectation failed
            2026-10-05T10:00:03.0Z ##[error]Process completed with exit code 1.
            """)
        self.assertEqual([cf.where(f) for f in cf.extract_failures(log)], ["RealTests.swift:9"])

    def test_the_list_is_capped(self) -> None:
        log = "".join(f"✘ Test t{i}() recorded an issue at T{i}Tests.swift:{i}:1: no\n" for i in range(30))
        self.assertEqual(len(cf.extract_failures(log + "##[error]Process completed with exit code 1.\n")),
                         cf.MAX_FAILURES_PER_JOB)


class OwnershipTests(unittest.TestCase):
    def comment(self, report: dict, files: list[str], main: tuple[dict, list[dict]] | None = None) -> str:
        issue, comments = main or (None, [])
        gh = FakeGitHub(files=files, main_issue=issue, main_comments=comments)
        cf.act(gh, cf.Writer(gh, dry_run=True), ActTests.RUN, report)  # type: ignore[arg-type]
        return cf.render_comment(report, "line")

    @staticmethod
    def verdict(body: str) -> str:
        return body.splitlines()[2]

    def test_17074_its_own_test_files_are_yours(self) -> None:
        body = self.comment(red_report(PR_17074_LOG), PR_17074_FILES)
        self.assertTrue(body.startswith(cf.MARKER))
        self.assertEqual(self.verdict(body),
                         "**Yours to fix:** `CloudPortsVPNAffordanceTests.swift:285` (a file this PR changes), "
                         "`DeviceDiscoverabilityGatingTests.swift:20` (a file this PR changes).")
        self.assertIn("- **yours** `CloudPortsVPNAffordanceTests.swift:285`", body)

    def test_a_compile_error_in_a_changed_file_is_yours_with_its_line(self) -> None:
        body = self.comment(red_report(PR_17232_LOG, "macos / macOS compile admission"),
                            ["Sources/AppDelegate.swift", "Sources/Panels/BrowserPanel.swift"])
        self.assertTrue(self.verdict(body).startswith(
            "**Yours to fix:** compile error in `Sources/AppDelegate.swift:20553` "
            "`cannot find type 'UpdateRelaunchBlockers' in scope` (a file this PR changes)"))
        self.assertNotIn("read-only cache client", body)

    def test_a_failure_main_shares_is_not_yours(self) -> None:
        # The real #17232 did not touch AppDelegate.swift: main broke it (#17368), and main's full
        # suite failed the same way, at other line numbers.
        main_failures = [{**f, "line": f["line"] + 3} for f in cf.extract_failures(PR_17232_LOG)]
        body = self.comment(red_report(PR_17232_LOG, "macos / macOS compile admission"),
                            ["Sources/Panels/BrowserPanel.swift"], main_issue(main_failures))
        self.assertTrue(self.verdict(body).startswith("**Not yours:** compile error in `Sources/AppDelegate.swift:20553`"))
        self.assertIn("also fails on main (#17300); merge main once it is fixed there.", self.verdict(body))
        self.assertIn("- **also red on main**", body)

    def test_a_failure_neither_owned_nor_on_main_is_probably_yours(self) -> None:
        # #17233: the failing suites test code the PR changed, under other names.
        body = self.comment(red_report(PR_17074_LOG), ["Sources/Cloud/CloudTreeNode.swift"], main_issue([]))
        self.assertTrue(self.verdict(body).startswith("**Probably yours:** `CloudPortsVPNAffordanceTests.swift:285`"))
        self.assertIn("not on main's latest full suite", self.verdict(body))
        body = self.comment(red_report(PR_17074_LOG), ["Sources/Cloud/CloudTreeNode.swift"])
        self.assertIn("not on main, whose full suite is green", self.verdict(body))

    def test_a_test_of_a_changed_source_file_is_yours(self) -> None:
        item = cf.failure("test", "cmuxTests/DevicesCloudTreeBuilderTests.swift", 48, "builds")
        self.assertEqual(cf.owner(item, ["Sources/Cloud/DevicesCloudTreeBuilder.swift"], []),
                         (cf.YOURS, "tests DevicesCloudTreeBuilder.swift, which this PR changes"))

    def test_machine_failures_keep_their_verdict(self) -> None:
        report = red_report(RESTORE_FAILED)
        self.assertEqual(report["jobs"][0]["failures"], [])
        self.assertTrue(self.verdict(cf.render_comment(report, "re-ran", True)).startswith("**Machine:**"))

    def test_main_failure_data_survives_log_text_that_closes_a_comment(self) -> None:
        item = cf.failure("compile", "Sources/X.swift", 1, message="expected '-->' here")
        marker = cf.main_failures_marker({"id": 1, "head_sha": "c"}, [item])
        self.assertEqual(marker.count("-->"), 1)
        self.assertEqual(cf.parse_main_failures(["old", marker])["keys"], [cf.failure_key(item)])


class StaleAndSkippedTests(unittest.TestCase):
    OLD = "2957faacff" + "0" * 30
    NEW = "b5691441b0" + "0" * 30

    def passed_body(self, head: str) -> str:
        return cf.render_comment({"run_id": 1, "attempt": 1, "head_sha": head, "run_url": "u",
                                  "conclusion": "success", "jobs": [], "macos_ran": True}, "")

    def test_a_pass_for_an_older_head_turns_pending_when_the_new_heads_ci_starts(self) -> None:
        gh = FakeGitHub(head=self.NEW, comments=[bot_comment(self.passed_body(self.OLD))])
        run = {**ActTests.RUN, "head_sha": self.NEW, "status": "requested", "html_url": "https://run/2"}
        writer = cf.Writer(gh, dry_run=True)
        self.assertEqual(cf.act_requested(gh, writer, run)["line"], "marked pending on b5691441b0")
        (entry,) = writer.log
        self.assertIn("would PATCH repos/manaflow-ai/cmux/issues/comments/99", entry)
        self.assertIn("**Pending:** CI is running on `b5691441b0` ([run](https://run/2)); the result below was "
                      "for `2957faacff`", entry)
        self.assertNotIn("**Passes:**", entry)
        self.assertEqual(cf.verdict_of(attribution(entry)).split(":")[0], "**Pending")
        self.assertIn("Last result: Passes: CI passes on `2957faacff`.", entry)
        # Once pending on this head, a second start (a re-run) leaves it alone.
        gh = FakeGitHub(head=self.NEW, comments=[bot_comment(entry.split("\n", 1)[1])])
        writer = cf.Writer(gh, dry_run=True)
        self.assertEqual(cf.act_requested(gh, writer, run)["line"], "nothing to mark")
        self.assertEqual(writer.log, [])

    def test_a_legacy_pass_comment_is_rewritten_when_an_older_heads_run_completes(self) -> None:
        legacy = f"{cf.MARKER}\n### CI failure attribution\n\nCI passes on `{self.OLD[:10]}` (run).\n"
        gh = FakeGitHub(head=self.NEW, comments=[bot_comment(legacy)])
        result = cf.act(gh, cf.Writer(gh, dry_run=False), {**ActTests.RUN, "head_sha": self.OLD},
                        {**red_report(PR_17074_LOG), "head_sha": self.OLD})
        self.assertEqual(result["line"], "marked pending on b5691441b0")
        self.assertEqual(gh.calls, [("PATCH", "repos/manaflow-ai/cmux/issues/comments/99")])

    def test_a_pr_merged_before_its_ci_finished_still_hears_it_and_is_not_rerun(self) -> None:
        gh = FakeGitHub(state="closed", merged=True, files=PR_17074_FILES)
        writer = cf.Writer(gh, dry_run=True)
        result = cf.act(gh, writer, ActTests.RUN, red_report(PR_17074_LOG))
        self.assertFalse(result["rerun"])
        (entry,) = writer.log
        self.assertIn("would POST repos/manaflow-ai/cmux/issues/7/comments", entry)
        self.assertIn("This PR merged before its CI finished: fix forward on main.", entry)
        gh = FakeGitHub(state="closed", merged=True)
        self.assertTrue(cf.act(gh, cf.Writer(gh, False), ActTests.RUN, red_report(RESTORE_FAILED))["line"]
                        .startswith("Not re-run: this PR has merged"))

    def test_a_green_run_whose_macos_jobs_never_ran_is_not_reported_green(self) -> None:
        jobs = [job(1, "macos", conclusion="skipped"), job(2, "macOS admission gate", conclusion="skipped"),
                job(3, "guards / workflow-guard-tests / ci", conclusion="success"),
                job(4, "macos / macOS status", conclusion="success")]
        self.assertFalse(cf.macos_ran(jobs))
        self.assertTrue(cf.macos_ran([job(5, "macos / macOS compile admission", conclusion="success")]))
        # Routing skipped macOS (nothing for it, or an admitted compile reused): not a gap.
        routed = jobs + [job(6, "changes", conclusion="success"), job(7, "Fast static checks", conclusion="success")]
        self.assertEqual(cf.macos_blocked(routed), "")
        blocked = jobs + [job(6, "changes", conclusion="success"), job(7, "Fast static checks", conclusion="skipped")]
        self.assertEqual(cf.macos_blocked(blocked), "`Fast static checks` skipped")
        green = {"run_id": 1, "attempt": 1, "head_sha": "a" * 40, "run_url": "u", "conclusion": "success",
                 "jobs": [], "macos_ran": False, "macos_blocked": cf.macos_blocked(blocked)}
        gh = FakeGitHub(files=["Sources/AppDelegate.swift"])
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, dict(green))
        (entry,) = writer.log
        self.assertIn("**Not verified:** macOS jobs did not run: compile and app tests were skipped on `aaaaaaaaaa`",
                      entry)
        self.assertNotIn("**Passes:**", entry)
        self.assertIn("`Fast static checks` skipped (the `macos` job needs both to succeed)", entry)
        gh = FakeGitHub(files=["Sources/AppDelegate.swift"])
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, {**green, "macos_blocked": cf.macos_blocked(routed)})
        self.assertEqual(writer.log, [])
        # A docs-only PR that routes nothing to macOS stays quiet.
        gh = FakeGitHub(files=["docs/ci/merge-main.md"])
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, dict(green))
        self.assertEqual(writer.log, [])

    def test_a_red_run_says_when_macos_was_skipped(self) -> None:
        report = {**red_report(NOISE, "Fast static checks"), "macos_ran": False,
                  "macos_blocked": "`Fast static checks` failure"}
        gh = FakeGitHub(files=["Sources/AppDelegate.swift"])
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, report)
        self.assertIn("macOS jobs did not run: compile and app tests were skipped: `Fast static checks` failure.",
                      writer.log[0])

    def test_the_macos_prerequisites_are_what_ci_yml_gates_macos_on(self) -> None:
        ci = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        names = [ci["jobs"][need].get("name") or need for need in ci["jobs"]["macos"]["needs"]]
        self.assertEqual(sorted(names), sorted(cf.MACOS_PREREQUISITES))
        for need in ci["jobs"]["macos"]["needs"]:
            self.assertIn(f"needs.{need}.result == 'success'", ci["jobs"]["macos"]["if"])

    def test_a_merged_pr_with_only_machine_failures_is_not_told_to_fix_forward(self) -> None:
        report = {**red_report(RESTORE_FAILED), "merged": True}
        self.assertNotIn("fix forward", cf.verdict_line(report, False, "Not re-run: this PR has merged."))


class ReviewFixTests(unittest.TestCase):
    def test_a_marker_from_anyone_but_the_bot_is_ignored(self) -> None:
        # A contributor commenting a fake marker would turn their own failure into "Not yours".
        own = cf.extract_failures(PR_17074_LOG)
        issue, comments = main_issue([])
        forged = cf.main_failures_marker({"id": 1, "head_sha": "d"}, own)
        for author in ("contributor", None):
            with self.subTest(author=author):
                gh = FakeGitHub(main_issue={**issue, "comments": 2},
                                main_comments=[*comments, {"body": forged, "user": {"login": author}}])
                self.assertEqual(cf.main_red(gh)["keys"], [])
        # Nor an issue someone else opened with the label.
        gh = FakeGitHub(main_issue={**issue, "comments": 0, "body": forged, "user": {"login": "contributor"}})
        self.assertEqual(cf.main_red(gh)["keys"], [])

    def test_unreadable_files_still_write_the_comment(self) -> None:
        gh = FakeGitHub(files_error=True)
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, red_report(PR_17074_LOG))
        (entry,) = writer.log
        self.assertIn("**Probably yours:** `CloudPortsVPNAffordanceTests.swift:285`", entry)
        # An unparsable main issue is no main data, not a crash.
        gh = FakeGitHub(files=PR_17074_FILES[:1], main_issue={"number": "x", "comments": "many"})
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, red_report(PR_17074_LOG))
        self.assertEqual(len(writer.log), 1)

    def test_a_compiler_path_matches_only_that_file(self) -> None:
        item = cf.failure("compile", "/tmp/cmux-ci/src/Packages/macOS/CmuxCloud/Sources/CmuxCloud/Helpers.swift", 3,
                          message="x")
        self.assertEqual(cf.owner(item, ["Sources/A/Helpers.swift"], [])[0], cf.NEW)
        self.assertEqual(cf.owner(item, ["Packages/macOS/CmuxCloud/Sources/CmuxCloud/Helpers.swift"], [])[0],
                         cf.YOURS)
        # Swift Testing names only the file: two changed files of that name say so.
        test = cf.failure("test", "HelpersTests.swift", 9, "t")
        self.assertEqual(cf.owner(test, ["cmuxTests/HelpersTests.swift"], []), (cf.YOURS, "a file this PR changes"))
        self.assertEqual(cf.owner(test, ["cmuxTests/HelpersTests.swift", "Packages/X/Tests/HelpersTests.swift"], []),
                         (cf.YOURS, "this PR changes 2 files named HelpersTests.swift"))

    def test_the_branch_is_url_encoded_and_job_names_cannot_break_out(self) -> None:
        gh = FakeGitHub(closed=[{"number": 9, "head": {"sha": "a" * 40}, "merged_at": "t"}])
        run = {"id": 1, "head_sha": "a" * 40, "head_branch": "feat/a&b#c", "pull_requests": [],
               "head_repository": {"full_name": "fork/cmux"}}
        self.assertEqual(cf.run_pull(gh, run)[0], 9)
        self.assertIn("head=fork%3Afeat%2Fa%26b%23c&", gh.reads[-1])
        report = red_report("no signature", "evil `job` name")
        self.assertIn("`evil 'job' name` failed", cf.verdict_line(report, False, ""))


# Run 37388340030 attempt 3 (#17258), "macos / app-host unit tests (changed
# suites)", trimmed: a crash #15409 and #16048 also hit (issue #17483), which
# the comment called "Probably yours".
PR_17258_CRASH_LOG = textwrap.dedent("""\
    2026-10-06T00:42:32.9827160Z ##[group]Run scripts/ci/run-app-host-unit-batches.sh
    2026-10-06T00:42:32.9827550Z \x1b[36;1mscripts/ci/run-app-host-unit-batches.sh\x1b[0m
    2026-10-06T00:42:32.9879150Z ##[endgroup]
    2026-10-06T00:51:22.7162210Z Test Case '-[cmuxTests.TerminalNotificationDirectInteractionTests testKeyDownRecoveryDoesNotRecreateClosedSurface]' started.
    2026-10-06T00:51:27.7329470Z *** Signal 11: Backtracing from 0x18717e124... done ***
    2026-10-06T00:51:27.7330000Z *** Program crashed: Bad pointer dereference at 0x000048300000021f ***
    2026-10-06T00:53:23.6044660Z Failing tests:
    2026-10-06T00:53:23.6045110Z \tTerminalNotificationDirectInteractionTests.testKeyDownRecoveryDoesNotRecreateClosedSurface()
    2026-10-06T00:53:33.7298960Z incomplete app-host run: app host restarted after test execution
    2026-10-06T00:53:33.7302110Z RATCHET_NEW_FAILURE TerminalNotificationDirectInteractionTests/testKeyDownRecoveryDoesNotRecreateClosedSurface()
    2026-10-06T00:53:33.7362680Z ##[error]Process completed with exit code 65.
    """)
PR_17258_FILES = ["Sources/Panels/BrowserPanel.swift", "cmuxTests/BrowserLinkHoverURLSettingsFileTests.swift"]
TEST_KEY = ("test:TerminalNotificationDirectInteractionTests.swift:"
            "TerminalNotificationDirectInteractionTests.testKeyDownRecoveryDoesNotRecreateClosedSurface()")
CRASH_KEY = f"crash:Bad pointer dereference in {TEST_KEY}"


# The seen-record tests run at this fixed time (KnownElsewhereTests patches cf.now_utc).
NOW = "2026-10-06T12:00:00Z"


def days_ago(days: float) -> str:
    from datetime import datetime, timedelta

    return (datetime.fromisoformat(NOW.replace("Z", "+00:00")) - timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")


class MainStateTests(unittest.TestCase):
    """Only a main whose latest full-suite run passed is called green."""

    def verdict(self, gh: FakeGitHub) -> str:
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, ActTests.RUN, red_report(PR_17258_CRASH_LOG))  # type: ignore[arg-type]
        (entry,) = [e for e in writer.log if "/issues/7/comments" in e.splitlines()[0]]
        return attribution(entry).splitlines()[2]

    def test_no_open_issue_and_a_green_latest_run_is_green(self) -> None:
        gh = FakeGitHub(files=PR_17258_FILES)
        self.assertEqual(cf.main_red(gh), {"state": cf.MAIN_GREEN, "keys": []})
        self.assertIn("not on main, whose full suite is green", self.verdict(gh))

    def test_17258_a_red_main_without_a_readable_issue_is_not_green(self) -> None:
        # The workflow's token had no `issues` permission, so the label search came back empty while
        # #17286 was open and main's latest full suite (run 37393414697) was red.
        gh = FakeGitHub(files=PR_17258_FILES, main_runs=[main_run("cancelled", "2026-10-06T01:00:00Z"),
                                                         main_run("failure")])
        self.assertEqual(cf.main_red(gh)["state"], cf.MAIN_RED)
        verdict = self.verdict(gh)
        # No issue lists main's failures, so it cannot say this one is not among them.
        self.assertIn("main's latest full suite is red too, and its failures could not be read", verdict)
        self.assertNotIn("not on main", verdict)
        self.assertNotIn("green", verdict)

    def test_an_unreadable_main_is_not_green(self) -> None:
        for gh in (FakeGitHub(files=PR_17258_FILES, main_runs=[]),
                   FakeGitHub(files=PR_17258_FILES, main_runs_error=True),
                   FakeGitHub(files=PR_17258_FILES, main_issue={"number": "x", "comments": "many"})):
            with self.subTest(runs=gh.main_runs, error=gh.main_runs_error):
                verdict = self.verdict(gh)
                self.assertTrue(verdict.startswith("**Probably yours:**"))
                self.assertNotIn("green", verdict)
                self.assertIn("main's full-suite result could not be read", verdict)

    def test_an_open_issue_is_red(self) -> None:
        issue, comments = main_issue([])
        gh = FakeGitHub(files=PR_17258_FILES, main_issue=issue, main_comments=comments, main_runs_error=True)
        self.assertEqual(cf.main_red(gh)["state"], cf.MAIN_RED)
        self.assertIn("not on main's latest full suite", self.verdict(gh))


class KnownElsewhereTests(unittest.TestCase):
    """A failure the bot saw on another pull request's run is likely flaky, not this PR's."""

    SAME_REPO_RUN = {**ActTests.RUN, "head_repository": {"full_name": "manaflow-ai/cmux"}}
    FORK_RUN = {**ActTests.RUN, "head_repository": {"full_name": "someone/cmux"}}

    def setUp(self) -> None:
        from unittest import mock

        patcher = mock.patch.object(cf, "now_utc", return_value=NOW)
        patcher.start()
        self.addCleanup(patcher.stop)

    @staticmethod
    def seen(record: dict, login: str = cf.BOT) -> dict:
        return {"number": cf.SEEN_ISSUE, "body": "Full-suite CI on `main` failed at older\n\n" + cf.seen_marker(record),
                "user": {"login": login}}

    def act(self, gh: FakeGitHub, run: dict | None = None) -> tuple[str, list[str]]:
        writer = cf.Writer(gh, dry_run=True)
        cf.act(gh, writer, run or self.SAME_REPO_RUN, red_report(PR_17258_CRASH_LOG))  # type: ignore[arg-type]
        (comment,) = [e for e in writer.log if "/issues/7/comments" in e.splitlines()[0]]
        return attribution(comment), [e for e in writer.log if f"/issues/{cf.SEEN_ISSUE}" in e.splitlines()[0]]

    def test_17258_a_crash_other_prs_hit_is_likely_flaky_not_yours(self) -> None:
        record = {TEST_KEY: {"15409": days_ago(3)}, CRASH_KEY: {"16048": days_ago(1)}}
        body, _ = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
        verdict = body.splitlines()[2]
        self.assertTrue(verdict.startswith("**Seen on other PRs too (likely flaky):** "), verdict)
        self.assertIn("`TerminalNotificationDirectInteractionTests.swift`", verdict)
        self.assertIn("crash `Bad pointer dereference`", verdict)
        self.assertNotIn("Probably yours", body)
        self.assertNotIn("#15409", body)  # no cross-reference noise on the other PRs
        self.assertIn("- **seen on other PRs** crash `Bad pointer dereference`", body)

    def test_a_failure_seen_only_on_this_pr_or_long_ago_is_still_probably_yours(self) -> None:
        for record in ({TEST_KEY: {"7": days_ago(0)}, CRASH_KEY: {"7": days_ago(0)}},
                       {TEST_KEY: {"15409": days_ago(cf.SEEN_DAYS + 1)}}):
            with self.subTest(record=record):
                body, _ = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
                self.assertTrue(body.splitlines()[2].startswith("**Probably yours:**"))

    def test_a_pr_that_hit_it_after_this_one_does_not_hide_this_ones_regression(self) -> None:
        # A PR stacked on this one, or a copy of its change, fails the same way later.
        record = {TEST_KEY: {"7": days_ago(3), "101": days_ago(1)}, CRASH_KEY: {"7": days_ago(3), "101": days_ago(0)}}
        body, writes = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
        self.assertTrue(body.splitlines()[2].startswith("**Probably yours:**"), body.splitlines()[2])
        self.assertNotIn("Seen on other PRs", body)
        self.assertEqual(writes, [])  # first sightings are kept, so nothing changed

    def test_the_pr_that_started_it_outlives_the_ones_that_hit_it_later(self) -> None:
        later = {str(101 + i): days_ago(2 - i * 0.1) for i in range(cf.MAX_SEEN_PRS + 2)}
        record = {TEST_KEY: {"7": days_ago(3), **later}, CRASH_KEY: {"7": days_ago(3), **later}}
        self.assertIn("7", cf.prune_seen(record, NOW)[TEST_KEY])
        body, _ = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
        self.assertTrue(body.splitlines()[2].startswith("**Probably yours:**"), body.splitlines()[2])

    def test_a_pr_that_failed_earlier_the_same_day_counts(self) -> None:
        record = {TEST_KEY: {"15409": days_ago(1 / 24)}, CRASH_KEY: {"16048": days_ago(1 / 24)}}
        body, _ = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
        self.assertTrue(body.splitlines()[2].startswith("**Seen on other PRs too (likely flaky):** "))

    def test_a_broken_record_still_comments(self) -> None:
        from unittest import mock

        record = {TEST_KEY: {"15409": days_ago(1)}}
        with mock.patch.object(cf, "parse_seen", side_effect=ValueError("bad")):
            body, writes = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
        self.assertTrue(body.splitlines()[2].startswith("**Probably yours:**"))
        self.assertEqual(writes, [])

    def test_a_crash_counts_only_with_the_test_it_crashed(self) -> None:
        # "Bad pointer dereference" alone names no test: another test's crash is not this one.
        record = {TEST_KEY: {"15409": days_ago(1)},
                  "crash:Bad pointer dereference in test:OtherTests.swift:OtherTests.testX()": {"16048": days_ago(1)}}
        body, _ = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)))
        verdict = body.splitlines()[2]
        self.assertTrue(verdict.startswith("**Probably yours:** crash `Bad pointer dereference`"), verdict)
        self.assertIn("Seen on other PRs too (likely flaky): `TerminalNotificationDirectInteractionTests.swift`",
                      verdict)

    def test_a_record_anyone_but_the_bot_wrote_is_ignored(self) -> None:
        record = {TEST_KEY: {"15409": days_ago(1)}, CRASH_KEY: {"16048": days_ago(1)}}
        body, writes = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record, "contributor")))
        self.assertTrue(body.splitlines()[2].startswith("**Probably yours:**"))
        self.assertEqual(writes, [])

    def test_a_same_repo_prs_failures_are_recorded_in_place_quietly(self) -> None:
        old = days_ago(cf.SEEN_DAYS + 5)
        gh = FakeGitHub(files=PR_17258_FILES, seen=self.seen({TEST_KEY: {"15409": days_ago(2)}, "test:Gone": {"1": old}}))
        _, writes = self.act(gh)
        (write,) = writes
        self.assertTrue(write.startswith(f"--- would PATCH repos/manaflow-ai/cmux/issues/{cf.SEEN_ISSUE}\n"), write)
        payload = write.split("\n", 1)[1]
        self.assertIn("Full-suite CI on `main` failed at older", payload)
        self.assertEqual(payload.count(cf.SEEN_PREFIX), 1)
        recorded = cf.parse_seen(payload)
        self.assertEqual(set(recorded[TEST_KEY]), {"15409", "7"})
        self.assertEqual(set(recorded[CRASH_KEY]), {"7"})
        self.assertNotIn("test:Gone", recorded)
        # Recorded again with nothing new: no write.
        gh = FakeGitHub(files=PR_17258_FILES, seen={"number": cf.SEEN_ISSUE, "body": payload,
                                                    "user": {"login": cf.BOT}})
        self.assertEqual(self.act(gh)[1], [])

    def test_a_fork_prs_failures_are_read_but_not_recorded(self) -> None:
        record = {TEST_KEY: {"15409": days_ago(1)}}
        body, writes = self.act(FakeGitHub(files=PR_17258_FILES, seen=self.seen(record)), self.FORK_RUN)
        self.assertIn("Seen on other PRs too (likely flaky)", body)
        self.assertEqual(writes, [])

    def test_own_files_and_main_failures_are_not_recorded(self) -> None:
        gh = FakeGitHub(files=["cmuxTests/TerminalNotificationDirectInteractionTests.swift"])
        _, writes = self.act(gh)
        (write,) = writes  # only the crash, which no changed file names
        recorded = cf.parse_seen(write.split("\n", 1)[1])
        self.assertEqual(set(recorded), {CRASH_KEY})

    def test_the_record_stays_under_githubs_body_limit(self) -> None:
        record = {f"test:Suite{i}.swift:" + "x" * 180: {str(1000 + i): days_ago(0)} for i in range(2000)}
        marker = cf.seen_marker(cf.prune_seen(record, days_ago(0)))
        self.assertLessEqual(len(marker), cf.MAX_SEEN_CHARS)
        self.assertEqual(marker.count("-->"), 1)

    def test_the_cap_counts_escaped_angle_brackets(self) -> None:
        # Swift Testing names like "a -> b": each `>` grows to six characters in the marker.
        record = {f"test:Suite{i}.swift:" + ">" * 80: {str(1000 + j): days_ago(0) for j in range(5)} for i in range(400)}
        marker = cf.seen_marker(cf.prune_seen(record, days_ago(0)))
        self.assertLessEqual(len(marker), cf.MAX_SEEN_CHARS)


class WorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))

    def test_follows_ci(self) -> None:
        on = self.workflow.get("on", self.workflow.get(True))
        self.assertEqual(on["workflow_run"]["workflows"], ["CI"])
        # One run per completion: `requested` doubled the runs and spent the
        # GITHUB_TOKEN budget (2026-10-26). An older head's comment goes pending
        # when the newer head's run completes.
        self.assertEqual(on["workflow_run"]["types"], ["completed"])
        only = self.workflow["jobs"]["attribute"]
        self.assertNotIn("requested", only["if"])
        self.assertIn("vars.CI_QUOTA_HOLD != '1'", only["if"])
        self.assertNotIn("requested", self.workflow["concurrency"]["group"])

    def test_runs_mains_script_and_never_checks_out_the_pull_request(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertNotIn("head_sha", text.split("steps:", 1)[1])
        self.assertNotIn("ref:", text)
        only = self.workflow["jobs"]["attribute"]
        self.assertEqual(only["permissions"]["actions"], "write")
        self.assertFalse(self.workflow["concurrency"]["cancel-in-progress"])
        self.assertNotIn("contents", {k for k, v in only["permissions"].items() if v == "write"})
        # Without it the label search returns no issue (main read as green) and the seen-record cannot be kept.
        self.assertEqual(only["permissions"]["issues"], "write")

    def test_every_gate_job_exists_under_the_name_the_jobs_api_reports(self) -> None:
        # The jobs API names a job by its display name, prefixed by the calling
        # job's for a reusable workflow ("macos / macOS status").
        ci = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        jobs: dict[str, dict] = {}
        for job_id, body in ci["jobs"].items():
            called = str(body.get("uses") or "")
            if called.startswith("./.github/workflows/"):
                callee = yaml.safe_load((ROOT / called.removeprefix("./")).read_text(encoding="utf-8"))
                for inner_id, inner in callee["jobs"].items():
                    jobs[f"{body.get('name') or job_id} / {inner.get('name') or inner_id}"] = inner
            else:
                jobs[str(body.get("name") or job_id)] = body
        for name in sorted(cf.GATE_JOBS):
            with self.subTest(name=name):
                self.assertIn(name, jobs, "a GATE_JOBS name no longer matches a CI job")
                self.assertTrue(jobs[name].get("needs"), f"{name} reads no `needs`, so it is not a gate")


def _census_log() -> str:
    """The trimmed job-117692683085 bun log that tests/test_ci_web_test_failure_census.py pins."""
    import importlib.util

    spec = importlib.util.spec_from_file_location("census_tests", ROOT / "tests/test_ci_web_test_failure_census.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)  # type: ignore[union-attr]
    return module.LOG


# The same bun output inside its `Run web test shard` step, which failed (job 117692683085's log).
WEB_SHARD_LOG = (
    f"2026-10-18T13:50:34.2863620Z ##[group]Run ./scripts/run-tests.sh --shard \"2/4\"\n"
    f"2026-10-18T13:50:34.2863872Z {ESC}[36;1m./scripts/run-tests.sh --shard \"2/4\"{ESC}[0m\n"
    "2026-10-18T13:50:34.2864000Z ##[endgroup]\n"
    + _census_log()
    + "2026-10-18T13:51:15.9010205Z ##[error]Process completed with exit code 1.\n"
)
WEB_SHARD = "web / Web tests (2/4)"
DEADLINE_TEST = "VM route answer deadlines > the window is measured from the request's start, with a floor"
DEADLINE_KEY = f"test:vm-route-deadlines.test.ts:{DEADLINE_TEST}"


class AttributionGate(unittest.TestCase):
    """The warm-pool gate skips the secret JIT `attribute` job only where act() provably writes nothing: a green run
    into feat-cmux-next whose pull request has no attribution comment. Anything else, or anything unread, runs it."""

    NEXT = {"number": 7, "base": {"ref": cf.NEXT_BASE, "repo": {"url": "https://api.github.com/repos/manaflow-ai/cmux"}}}

    def run_event(self, conclusion: str = "success", base: str = cf.NEXT_BASE, pulls: list | None = None) -> dict:
        pull = dict(self.NEXT, base=dict(self.NEXT["base"], ref=base))
        return {"id": 42, "head_sha": "a" * 40, "conclusion": conclusion, "run_attempt": 1,
                "pull_requests": [pull] if pulls is None else pulls}

    def test_green_next_without_a_comment_is_the_one_skip(self) -> None:
        need, why = cf.gate(FakeGitHub(comments=[bot_comment("unrelated status")]), self.run_event())
        self.assertFalse(need, why)

    def test_the_skip_matches_what_act_does_for_the_same_run(self) -> None:
        gh = FakeGitHub()
        run = self.run_event()
        report = cf.green_next_report(gh, run)
        self.assertIsNotNone(report)
        result = cf.act(gh, cf.Writer(gh, True), run, report)
        self.assertEqual(result["line"], "skipped: nothing reported on this pull request")
        self.assertFalse(cf.gate(gh, run)[0])

    def test_an_attribution_comment_runs_attribute(self) -> None:
        for login in cf.pr_status.BOTS:
            with self.subTest(login=login):
                gh = FakeGitHub(comments=[bot_comment(f"x\n{cf.MARKER}\ny", login=login)])
                self.assertTrue(cf.gate(gh, self.run_event())[0])

    def test_someone_elses_marker_is_not_the_bots(self) -> None:
        # act() reads only pr_status.BOTS' comments: a human quoting the marker changes nothing it writes.
        gh = FakeGitHub(comments=[bot_comment(cf.MARKER, login="octocat")])
        self.assertFalse(cf.gate(gh, self.run_event())[0])

    def test_red_cancelled_main_base_and_no_pull_request_run_attribute(self) -> None:
        cases = {"failure": self.run_event("failure"), "cancelled": self.run_event("cancelled"),
                 "main base": self.run_event(base="main"), "no pull request": self.run_event(pulls=[])}
        for name, run in cases.items():
            with self.subTest(case=name):
                self.assertTrue(cf.gate(FakeGitHub(), run)[0])

    def test_unread_comments_or_no_token_run_attribute(self) -> None:
        class Refused(FakeGitHub):
            def comments(self, number: int) -> list[dict]:
                raise RuntimeError("GET comments: HTTP 403 rate limit exceeded")
        self.assertTrue(cf.gate(Refused(), self.run_event())[0])
        self.assertTrue(cf.gate(None, self.run_event())[0])

    def test_main_writes_need_and_never_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            env = {"GITHUB_OUTPUT": str(out), "GITHUB_EVENT_PATH": str(Path(tmp) / "missing.json"),
                   "GH_TOKEN": "", "GITHUB_TOKEN": ""}
            with mock.patch.dict(os.environ, env):
                self.assertEqual(cf.main(["gate"]), 0)
            self.assertEqual(out.read_text(), "need=true\n")

    def test_workflow_gates_attribute_on_the_warm_pool(self) -> None:
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        gate, attribute = workflow["jobs"]["gate"], workflow["jobs"]["attribute"]
        self.assertIn("'cmux-linux'", gate["runs-on"])
        self.assertNotIn("secrets.", yaml.safe_dump(gate))
        self.assertEqual({k for k, v in gate["permissions"].items() if v == "write"}, set())
        self.assertIn("""contains(fromJSON('["success","cancelled"]'), github.event.workflow_run.conclusion)""", gate["if"])
        self.assertIn("(vars.CI_ATTRIBUTION_LINUX_GATE || '1') != '0'", gate["if"])
        self.assertEqual(attribute["needs"], "gate")
        # A skipped or failed gate leaves need empty: only an explicit `false` skips attribute.
        self.assertTrue(attribute["if"].startswith("${{ !cancelled() && "), attribute["if"])
        self.assertIn("needs.gate.outputs.need != 'false'", attribute["if"])
        self.assertIn("cmux-need-secret", attribute["runs-on"])
        step = next(s for s in gate["steps"] if s.get("id") == "gate")
        self.assertTrue(step["continue-on-error"])
        self.assertEqual(step["run"], 'python3 scripts/ci/classify_failures.py gate ${DISPATCH_RUN_ID:+--run-id "$DISPATCH_RUN_ID"}')
        self.assertEqual(step["env"]["DISPATCH_RUN_ID"], "${{ inputs.run_id }}")
        self.assertEqual(gate["permissions"].get("actions"), "read")

    def test_controller_dispatches_ask_the_gate_too(self) -> None:
        # 2026-12-14 08:47Z: 81 of the 120 queued Attribute dispatches were cancelled runs, each waiting for a secret VM.
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        gate, attribute = workflow["jobs"]["gate"], workflow["jobs"]["attribute"]
        self.assertIn("(github.event_name == 'workflow_dispatch' && inputs.run_id != '')", gate["if"])
        self.assertIn("(github.event_name == 'workflow_dispatch' && inputs.run_id != '' && needs.gate.outputs.need != 'false')",
                      attribute["if"])

    def test_a_cancelled_run_the_pull_request_moved_past_skips_without_a_comment(self) -> None:
        run = self.run_event("cancelled")
        for name, gh in {"newer head": FakeGitHub(head="b" * 40), "closed": FakeGitHub(state="closed")}.items():
            with self.subTest(case=name):
                need, why = cf.gate(gh, run)
                self.assertFalse(need, why)

    def test_the_cancelled_skip_matches_what_act_does_for_the_same_run(self) -> None:
        gh = FakeGitHub(head="b" * 40)
        run = self.run_event("cancelled")
        self.assertTrue(cf.moved_past(run, cf.run_pull(gh, run)))
        result = cf.act(gh, cf.Writer(gh, True), run, cf.bare_report(run))
        self.assertTrue(result["line"].startswith("skipped"), result)
        self.assertFalse(cf.gate(gh, run)[0])

    def test_a_cancelled_run_with_the_bots_comment_or_unread_runs_attribute(self) -> None:
        run = self.run_event("cancelled")
        marked = FakeGitHub(head="b" * 40, comments=[bot_comment(f"x\n{cf.MARKER}\ny")])
        self.assertTrue(cf.gate(marked, run)[0])

        class Refused(FakeGitHub):
            def comments(self, number: int) -> list[dict]:
                raise RuntimeError("GET comments: HTTP 403 rate limit exceeded")
        self.assertTrue(cf.gate(Refused(head="b" * 40), run)[0])
        # Still this pull request's head: attribute reports why it stopped.
        self.assertTrue(cf.gate(FakeGitHub(), run)[0])

    def test_gate_reads_a_dispatched_run_by_id(self) -> None:
        run = self.run_event("cancelled")

        class Dispatched(FakeGitHub):
            def run(self, run_id: int) -> dict:
                self.asked = run_id
                return run
        gh = Dispatched(head="b" * 40)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out), "GH_TOKEN": "t"}), \
                    mock.patch.object(cf, "GitHub", return_value=gh):
                self.assertEqual(cf.main(["gate", "--run-id", "42"]), 0)
            self.assertEqual(out.read_text(), "need=false\n")
        self.assertEqual(gh.asked, 42)

    def test_workflow_supports_controller_gate_switch_and_dispatch(self) -> None:
        workflow = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        on_block = workflow.get("on", workflow.get(True))
        self.assertIn("workflow_dispatch", on_block)
        self.assertIn("run_id", on_block["workflow_dispatch"]["inputs"])
        gate, attribute = workflow["jobs"]["gate"], workflow["jobs"]["attribute"]
        self.assertIn("vars.CI_CONTROLLER_ATTRIBUTION_GATE != '1'", gate["if"])
        self.assertIn("vars.CI_CONTROLLER_ATTRIBUTION_GATE != '1'", attribute["if"])
        self.assertIn("github.event_name == 'workflow_dispatch'", attribute["if"])
        act_step = next(s for s in attribute["steps"] if s.get("name") == "Attribute failures and re-run machine failures")
        self.assertIn("--run-id", act_step["run"])
        self.assertEqual(act_step["env"]["DISPATCH_RUN_ID"], "${{ inputs.run_id }}")


class WebTestTests(unittest.TestCase):
    """bun's `(fail)` lines from the web shards get an owner and enter the cross-PR record."""

    def test_a_failed_web_shard_yields_its_tests_with_their_files(self) -> None:
        (result,) = red_report(WEB_SHARD_LOG, WEB_SHARD)["jobs"]
        self.assertEqual((result["verdict"], result["signature"]), (cf.CODE, "bun-test-failure"))
        self.assertEqual([(f["kind"], f["file"], f["test"], f["message"]) for f in result["failures"]], [
            ("test", "web/tests/vm-route-deadlines.test.ts", DEADLINE_TEST, "timed out after 5000ms"),
            ("test", "web/tests/vm-workflows.test.ts", "VM workflows > pause records a wake", "failed"),
        ])
        self.assertEqual(cf.failure_key(result["failures"][0]), DEADLINE_KEY)

    def test_bun_output_outside_a_failed_step_does_not_count(self) -> None:
        self.assertEqual(cf.extract_failures(_census_log(), web_root="web/"), [])

    def test_only_a_web_shard_puts_its_paths_under_web(self) -> None:
        self.assertEqual(cf.web_root(WEB_SHARD), "web/")
        self.assertEqual(cf.web_root("web / Web typecheck"), "")
        self.assertEqual(cf.extract_failures(WEB_SHARD_LOG)[0]["file"], "tests/vm-route-deadlines.test.ts")

    def test_a_web_test_whose_file_the_pr_changes_is_yours(self) -> None:
        body = OwnershipTests().comment(red_report(WEB_SHARD_LOG, WEB_SHARD), ["web/tests/vm-workflows.test.ts"])
        verdict = OwnershipTests.verdict(body)
        self.assertTrue(verdict.startswith("**Yours to fix:** `vm-workflows.test.ts` (a file this PR changes). "
                                           "Also failing here, not on main: `vm-route-deadlines.test.ts`."), verdict)
        self.assertIn(f"- **new in this PR** `vm-route-deadlines.test.ts` `{DEADLINE_TEST}`: "
                      "`timed out after 5000ms`", body)

    def test_a_web_test_the_pr_may_not_own_points_at_the_import_graph_check(self) -> None:
        # The bot cannot build the import graph (it never fetches PR code), so it names the command that does.
        body = OwnershipTests().comment(red_report(WEB_SHARD_LOG, WEB_SHARD), ["web/services/vms/repository.ts"])
        pr = re.search(r"--pr (\d+) ", body)
        self.assertIsNotNone(pr, body)
        self.assertIn(f"`python3 scripts/ci/web_test_verdict.py --pr {pr.group(1)} "
                      "--file web/tests/vm-route-deadlines.test.ts`", body)
        owned = OwnershipTests().comment(red_report(WEB_SHARD_LOG, WEB_SHARD), ["web/bun.lock"])
        self.assertNotIn("web_test_verdict.py", owned)

    def test_a_same_named_file_elsewhere_is_not_yours(self) -> None:
        item = cf.failure("test", "web/tests/vm-workflows.test.ts", test="t")
        self.assertEqual(cf.owner(item, ["webviews/tests/vm-workflows.test.ts"], [])[0], cf.NEW)

    def test_a_pr_that_changes_the_web_test_runner_owns_every_web_test(self) -> None:
        item = cf.failure("test", "web/tests/vm-workflows.test.ts", test="t")
        self.assertEqual(cf.owner(item, ["web/bun.lock"], []),
                         (cf.YOURS, "this PR changes the web test runner (web/bun.lock)"))
        swift = cf.failure("test", "cmuxTests/FooTests.swift", 1, "t")
        self.assertEqual(cf.owner(swift, ["web/bun.lock"], [])[0], cf.NEW)

    def test_a_web_test_another_pr_hit_first_is_likely_flaky_and_is_recorded(self) -> None:
        from unittest import mock

        with mock.patch.object(cf, "now_utc", return_value=NOW):
            gh = FakeGitHub(seen=KnownElsewhereTests.seen({DEADLINE_KEY: {"21651": days_ago(1)}}))
            writer = cf.Writer(gh, dry_run=True)
            cf.act(gh, writer, KnownElsewhereTests.SAME_REPO_RUN, red_report(WEB_SHARD_LOG, WEB_SHARD))  # type: ignore[arg-type]
        (comment,) = [e for e in writer.log if "/issues/7/comments" in e.splitlines()[0]]
        self.assertIn("Seen on other PRs too (likely flaky): `vm-route-deadlines.test.ts`", comment)
        self.assertIn("**Probably yours:** `vm-workflows.test.ts`", comment)
        (write,) = [e for e in writer.log if f"/issues/{cf.SEEN_ISSUE}" in e.splitlines()[0]]
        recorded = cf.parse_seen(write.split("\n", 1)[1])
        self.assertEqual(set(recorded[DEADLINE_KEY]), {"21651", "7"})
        self.assertEqual(set(recorded["test:vm-workflows.test.ts:VM workflows > pause records a wake"]), {"7"})


if __name__ == "__main__":
    unittest.main()
