#!/usr/bin/env python3
"""ci/steps.toml [step.swift-test-compile]: same-repo pull requests hand the wait off to the controller."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class SwiftTestCompileHandoffTest(unittest.TestCase):
    PR_EVENT = {
        "pull_request": {"number": 7, "head": {"sha": "f" * 40, "repo": {"full_name": "o/r"}}},
        "repository": {"full_name": "o/r"},
    }

    def run_step(
        self,
        verdicts: dict[str, str],
        plan: str = "Packages/macOS/CmuxNext CmuxNextAppTests\n",
        event: dict | None = None,
        event_name: str = "",
        extra_env: dict[str, str] | None = None,
        merge_commit: bool = False,
    ):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "CI_TOOLS": str(root / "tools"),
                "GITHUB_EVENT_PATH": "",
                "GITHUB_EVENT_NAME": event_name,
            }
            env.pop("CI_SWIFT_TEST_COMPILE_HANDOFF", None)
            if extra_env:
                env.update(extra_env)
            (root / "tools").mkdir()
            if event is not None:
                (root / "tools" / "event.json").write_text(json.dumps(event), encoding="utf-8")
                env["GITHUB_EVENT_PATH"] = str(root / "tools" / "event.json")
            git = lambda *a: subprocess.run(["git", *a], cwd=root, env=env, check=True, capture_output=True)  # noqa: E731
            git("init", "-q")
            (root / "scripts" / "ci").mkdir(parents=True)
            (root / "scripts/ci/compile_test_plan.py").write_text(
                f"import sys\nsys.stdout.write({plan!r})\n", encoding="utf-8"
            )
            git("add", "-A")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD").stdout.decode().strip()
            words = {base: verdicts.get("base", "none")}
            if merge_commit:
                git("checkout", "-q", "-b", "pr-head")
                (root / "a.swift").write_text("x\n", encoding="utf-8")
                git("add", "-A")
                git("commit", "-qm", "pr")
                pr_sha = git("rev-parse", "HEAD").stdout.decode().strip()
                git("checkout", "-q", base)
                git("merge", "-q", "--no-ff", "-m", "merge", pr_sha)
                head = pr_sha
            else:
                (root / "a.swift").write_text("x\n", encoding="utf-8")
                git("add", "-A")
                git("commit", "-qm", "head")
                head = git("rev-parse", "HEAD").stdout.decode().strip()
            words[head] = verdicts.get("head", "none")
            if event is not None:
                words[event["pull_request"]["head"]["sha"]] = verdicts.get("head", "none")
            (root / "scripts/ci/fleet_compile_result.py").write_text(
                textwrap.dedent(f"""
                    import sys
                    a = sys.argv
                    assert a[a.index("--phase") + 1] == "test-compile" and a[a.index("--packages") + 1] == "CmuxNext"
                    open({str(root / "tools" / "reads")!r}, "a").write(" ".join(a[1:]) + "\\n")
                    print({words!r}[a[a.index("--sha") + 1]])
                """),
                encoding="utf-8",
            )
            run = ci_steps.load().steps["swift-test-compile"].run
            got = subprocess.run(["bash", "-c", run], cwd=root, env=env, capture_output=True, text=True)
            reads = root / "tools" / "reads"
            got.reads = reads.read_text(encoding="utf-8").splitlines() if reads.exists() else []
            return got

    def test_pull_request_hands_off_wait_to_controller(self) -> None:
        got = self.run_step({"head": "handed_off"}, event=self.PR_EVENT, event_name="pull_request")
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("::notice title=Swift test compile::", got.stdout)
        self.assertNotIn("::warning", got.stdout)
        self.assertEqual(len(got.reads), 1, got.reads)
        self.assertIn("--handoff", got.reads[0].split())
        self.assertIn("--pr", got.reads[0].split())

    def test_pull_request_already_failed_still_checks_base_without_handoff(self) -> None:
        got = self.run_step(
            {"head": "fail", "base": "pass"},
            event=self.PR_EVENT,
            event_name="pull_request",
            merge_commit=True,
        )
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        self.assertEqual(len(got.reads), 2, got.reads)
        self.assertIn("--handoff", got.reads[0].split())
        self.assertNotIn("--handoff", got.reads[1].split())

    def test_push_event_and_opt_out_do_not_hand_off(self) -> None:
        push_got = self.run_step({"head": "pass"}, event=self.PR_EVENT, event_name="push")
        self.assertEqual(push_got.returncode, 0, push_got.stdout + push_got.stderr)
        self.assertNotIn("--handoff", push_got.reads[0].split())

        opt_out = self.run_step(
            {"head": "pass"},
            event=self.PR_EVENT,
            event_name="pull_request",
            extra_env={"CI_SWIFT_TEST_COMPILE_HANDOFF": "0"},
        )
        self.assertEqual(opt_out.returncode, 0, opt_out.stdout + opt_out.stderr)
        self.assertNotIn("--handoff", opt_out.reads[0].split())

        base_got = self.run_step({"head": "fail", "base": "pass"}, event_name="push")
        self.assertEqual(base_got.returncode, 1, base_got.stdout + base_got.stderr)
        self.assertEqual(len(base_got.reads), 2, base_got.reads)
        self.assertNotIn("--handoff", base_got.reads[1].split())

    def test_swift_test_compile_is_not_reusable(self) -> None:
        # A handed_off exit 0 must never be stored in StepResults as a cached pass.
        step = ci_steps.load().steps["swift-test-compile"]
        self.assertFalse(ci_steps.reusable(step))


if __name__ == "__main__":
    unittest.main()
