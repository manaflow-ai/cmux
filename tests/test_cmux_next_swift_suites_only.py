#!/usr/bin/env python3
"""The fleet Swift step's suites-only mode (swift-test-fleet-step.sh and swift-test-fleet-wait.sh with SWIFT_SUITES_ONLY):
a pull request into feat-cmux-next runs only the Swift suites its change names, and the suite filter it sends to the
fleet stays within the 1024-byte env limit (cmux 2026-12-06-pr-swift-suites.md; scripts from manaflow-ai/cmux-infra#2038).
cmux's tests/test_cmux_next_pr_swift_suites.py keeps the workflow side: when cmux-next.yml schedules the step.

Usage: python3 tests/test_cmux_next_swift_suites_only.py
"""

from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def run_fleet_swift_suites(build_exit: int, broad_exit: int = 0, suite_exit: int = 0, extra_env: dict | None = None):
    """Run the fleet step through its gateway, replacing the commands that require a Mac."""
    steps = ROOT / "scripts/ci/cmux-next-steps"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "scripts/ci").mkdir(parents=True)
        (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
        (root / "cmux-tui").mkdir()
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        (root / "scripts/ci/timeout.sh").write_text(
            'shift 2\n'
            'case "$*" in\n'
            '  "swift build --build-tests") exit "$BUILD_EXIT" ;;\n'
            '  *swift-test-find-the-main-thread-heavy-suites.sh*)\n'
            '    echo "CMUX_NEXT_MAIN_THREAD_HEAVY=HeavyTests" >> "$GITHUB_ENV" ;;\n'
            '  *swift-test-package-tests.sh*)\n'
            '    touch "$RUNNER_TEMP/cmux-next-spilled-shards.json"\n'
            '    exit "$BROAD_EXIT" ;;\n'
            '  *swift-test-with-hang-sampler.sh*--filter*)\n'
            '    echo "$*" >> "$RUNNER_TEMP/calls"\n'
            '    exit "${SUITE_EXIT:-0}" ;;\n'
            'esac\n'
        )
        client = root / "fleet-client"
        client.write_text('#!/usr/bin/env bash\nexec bash "$FLEET_STEP"\n')
        client.chmod(0o755)
        output, summary = root / "output", root / "summary"
        done = subprocess.run(
            ["bash", str(steps / "swift-test-fleet-wait.sh")],
            cwd=root,
            env={
                "PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "GITHUB_OUTPUT": str(output),
                "GITHUB_STEP_SUMMARY": str(summary), "CMUX_CI_CLIENT": str(client), "REF": "f" * 40,
                "FLEET_STEP": str(steps / "swift-test-fleet-step.sh"), "SWIFT_TARGETS": "all",
                "BUILD_EXIT": str(build_exit), "BROAD_EXIT": str(broad_exit), "SUITE_EXIT": str(suite_exit),
                **(extra_env or {}),
            },
            capture_output=True, text=True, timeout=15,
        )
        rows = re.findall(r"^- (.*): exit (\d+) \(\d+s\)$", summary.read_text(), re.MULTILINE)
        if extra_env is None:
            return done.returncode, output.read_text().strip(), rows
        calls = (root / "calls").read_text() if (root / "calls").exists() else ""
        return done.returncode, output.read_text().strip(), rows, calls


class SwiftSuitesOnly(unittest.TestCase):
    """cmux#75493 (a10c65b) changed CmuxNextBrowser and its tests; on its pull request only those suites should run."""

    PRIORITY = r".*(BrowserSharedStoresTests|OneTimeCodeFieldScriptTests|VerificationFieldAnchorTests|VerificationPageScriptsTests)\."

    def test_a_filter_past_the_fleet_env_limit_keeps_the_suites_that_fit(self):
        suites = [f"Suite{i:02d}WithALongEnoughNameTests" for i in range(40)]
        long_filter = ".*(" + "|".join(suites) + ")\\."
        self.assertGreater(len(long_filter), 1024)
        with tempfile.TemporaryDirectory() as tmp:
            client = Path(tmp) / "client"
            client.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$@" > "$ARGS_OUT"\nexit 0\n')
            client.chmod(0o755)
            done = subprocess.run(["bash", str(ROOT / "scripts/ci/cmux-next-steps/swift-test-fleet-wait.sh")],
                                  env={"PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "CMUX_CI_CLIENT": str(client),
                                       "REF": "f" * 40, "SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": long_filter,
                                       "ARGS_OUT": str(Path(tmp) / "args"), "GITHUB_OUTPUT": str(Path(tmp) / "out")},
                                  capture_output=True, text=True, timeout=15)
            args = (Path(tmp) / "args").read_text().splitlines()
        sent = next(a for a in args if a.startswith("SWIFT_PRIORITY_FILTER="))[len("SWIFT_PRIORITY_FILTER="):]
        self.assertLessEqual(len(sent.encode()), 1024)
        self.assertTrue(sent.startswith(".*(Suite00WithALongEnoughNameTests|") and sent.endswith(")\\."), sent)
        self.assertIn("left out to keep the filter within 1024 bytes", done.stdout)
        self.assertIn("SWIFT_SUITES_ONLY=1", args)

    def test_suites_only_runs_the_changed_suites_and_nothing_else(self):
        status, verdict, rows, calls = run_fleet_swift_suites(
            build_exit=0, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY})
        self.assertEqual((status, verdict), (0, "verdict=pass"))
        self.assertEqual([name for name, _ in rows], ["Select Xcode", "Web bundles", "Build package and tests",
                                                      "Compile string catalogs into the resource bundles",
                                                      "Find the main-thread-heavy suites",
                                                      "Run the changed Swift suites"])
        # The suites the full pass runs in processes of their own stay out of the shared run.
        self.assertIn(f"--filter {self.PRIORITY} --skip CloudBringBackTests|CommitBoundaryAppKitTests|HeavyTests", calls)
        status, verdict, rows, _ = run_fleet_swift_suites(
            build_exit=0, suite_exit=3, extra_env={"SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": self.PRIORITY})
        self.assertEqual((status, verdict), (1, "verdict=fail"))
        self.assertEqual(rows[-1], ("Run the changed Swift suites", "3"))


if __name__ == "__main__":
    unittest.main()
