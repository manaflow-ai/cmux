#!/usr/bin/env python3
"""A Swift change's own suites run on its pull request into feat-cmux-next (cmux-next.yml swift-test-fleet with
SWIFT_SUITES_ONLY, swift-test-fleet-step.sh and swift-test-fleet-wait.sh; 2026-12-06-pr-swift-suites.md).

Usage: python3 tests/test_cmux_next_pr_swift_suites.py
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from cmux_next_step_text import inline_steps  # noqa: E402

WORKFLOW = inline_steps((ROOT / ".github/workflows/cmux-next.yml").read_text())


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


class PullRequestSwiftSuites(unittest.TestCase):
    """A Swift change's own suites run on its pull request into feat-cmux-next (2026-12-06). cmux#75493 (a10c65b)
    changed CmuxNextBrowser and its tests; the path route named its suites (swift=true, swift_priority_filter below,
    run 47699854310) and every Swift test job skipped: swift-test-fleet never ran on a pull request and swift-test
    skips a feat-cmux-next base (2026-11-26-mac-jobs-after-merge.md). Now swift-test-fleet runs only those suites."""

    PRIORITY = r".*(BrowserSharedStoresTests|OneTimeCodeFieldScriptTests|VerificationFieldAnchorTests|VerificationPageScriptsTests)\."

    def context(self, **change):
        base = {"github.event_name": "pull_request", "github.event.action": "synchronize",
                "github.event.pull_request.base.ref": "feat-cmux-next", "github.event.pull_request.draft": False,
                "github.event.pull_request.labels.*.name": ["lane:polish"], "github.ref": "refs/pull/75493/merge",
                "github.event.pull_request.head.repo.full_name": "manaflow-ai/cmux",
                "github.repository": "manaflow-ai/cmux", "github.repository_owner": "manaflow-ai",
                "vars.CMUX_FLEET_CONTROLLER": "http://controller", "needs.web-bundles.result": "skipped",
                "needs.path_route.outputs.swift": "true", "needs.path_route.outputs.swift_priority_filter": self.PRIORITY,
                "needs.path_route.outputs.generated_host": "", "needs.push-head-preflight.outputs.current": ""}
        base.update(change)
        return base

    def test_a_swift_pull_request_schedules_its_swift_suites(self):
        sys.path.insert(0, str(ROOT / "tests"))
        from cmux_next_expr import evaluate  # noqa: E402
        job = yaml.safe_load(WORKFLOW)["jobs"]["swift-test-fleet"]
        self.assertTrue(evaluate(job["if"], self.context()))
        run = next(step for step in job["steps"] if step.get("id") == "run")
        self.assertEqual(run["env"]["SWIFT_PRIORITY_FILTER"], "${{ needs.path_route.outputs.swift_priority_filter }}")
        self.assertEqual(evaluate(run["env"]["SWIFT_SUITES_ONLY"], self.context()), "1")
        self.assertIn(evaluate(run["env"]["SWIFT_SUITES_ONLY"], self.context(**{"github.event_name": "workflow_dispatch"})),
                      ("", False))
        # Not on a draft, a fork, a head whose route names no suite, an unrelated label event, or with the switch off.
        for change in ({"github.event.pull_request.draft": True},
                       {"github.event.pull_request.head.repo.full_name": "someone/cmux"},
                       {"needs.path_route.outputs.swift_priority_filter": ""},
                       {"needs.path_route.outputs.swift": "false"},
                       {"github.event.action": "labeled", "github.event.label.name": "lane:polish"},
                       {"vars.CI_PR_SWIFT_SUITES": "0"}):
            with self.subTest(change=change):
                self.assertFalse(evaluate(job["if"], self.context(**change)))
        # The post-merge paths keep their switch: a dispatch still needs CI_CMUX_NEXT_SWIFT_TEST_STEP.
        dispatch = self.context(**{"github.event_name": "workflow_dispatch", "needs.push-head-preflight.outputs.current": "true"})
        self.assertFalse(evaluate(job["if"], dispatch))
        self.assertTrue(evaluate(job["if"], {**dispatch, "vars.CI_CMUX_NEXT_SWIFT_TEST_STEP": "1"}))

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
