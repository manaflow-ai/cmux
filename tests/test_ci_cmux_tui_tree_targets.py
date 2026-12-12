#!/usr/bin/env python3
"""The tree-addressed cmux-tui publication carries the Linux daemon too.

Linux daemon mode (GPUI) fetches cmux-tui by the same tree key as the macOS
app (scripts/cmux-next/pin-cmux-tui.sh fetch picks the host's target). The
tree publisher in cmux-tui-artifacts.yml (publish-tree) must therefore download the Linux
musl build artifacts beside the macOS one, and take the list of companions
from the publisher (scripts/ci/publish-cmux-tui-tree.py --list-companions)
instead of a hand-written copy that can drift from it.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
TREE_JOBS = ("publish-tree",)
ARTIFACTS = ("cmux-tui-aarch64-apple-darwin", "cmux-tui-x86_64-unknown-linux-musl",
             "cmux-tui-aarch64-unknown-linux-musl")
JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", re.M)


def jobs(text: str) -> dict[str, str]:
    body = text[text.index("\njobs:\n") + len("\njobs:\n"):]
    headers = list(JOB_HEADER.finditer(body))
    return {m.group(1): body[m.start():headers[i + 1].start() if i + 1 < len(headers) else len(body)]
            for i, m in enumerate(headers)}


class TreeTargets(unittest.TestCase):
    def test_tree_publishers_download_every_target(self) -> None:
        all_jobs = jobs(WORKFLOW.read_text(encoding="utf-8"))
        for job in TREE_JOBS:
            with self.subTest(job=job):
                block = all_jobs[job]
                for artifact in ARTIFACTS:
                    self.assertRegex(block, rf"(?m)^\s+name: {re.escape(artifact)}$",
                                     f"{job} does not download {artifact}")

    def test_tree_publishers_read_the_companion_list_from_the_publisher(self) -> None:
        all_jobs = jobs(WORKFLOW.read_text(encoding="utf-8"))
        for job in TREE_JOBS:
            with self.subTest(job=job):
                block = all_jobs[job]
                self.assertIn("--list-companions", block)
                self.assertNotIn('"cmux-tui-cloud-server-aarch64-apple-darwin")', block,
                                 f"{job} still hand-lists the companions")
                self.assertNotRegex(block, r"for asset in cmux-tui-aarch64-apple-darwin ",
                                    f"{job} still hand-lists the repair downloads")

    def test_the_tree_verification_checks_the_linux_daemon(self) -> None:
        block = jobs(WORKFLOW.read_text(encoding="utf-8"))["publish-tree"]
        verify = block[block.index("- name: Verify the tree publication"):]
        self.assertIn("x86_64-unknown-linux-musl", verify)
        self.assertIn("aarch64-unknown-linux-musl", verify)


class RcDarwinRetryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def dependency_closure(self, name):
        todo = list(self.doc[name].get("needs", []))
        visited = set()
        while todo:
            job = todo.pop()
            if job in visited:
                continue
            visited.add(job)
            needs = self.doc[job].get("needs", [])
            todo.extend([needs] if isinstance(needs, str) else needs)
        return visited

    def test_intel_fallback_never_waits_on_arm_or_linux(self):
        prerequisites = self.dependency_closure("build-darwin-fallback-intel")
        self.assertIn("build-intel", prerequisites)
        self.assertNotIn("build", prerequisites)
        self.assertNotIn("build-linux", prerequisites)
        self.assertNotIn("darwin-fallback-plan", prerequisites)
        self.assertIn("needs.build-intel.result == 'failure'", self.doc["darwin-fallback-plan-intel"]["if"])
        self.assertIn("needs.build-intel.result == 'cancelled'", self.doc["darwin-fallback-plan-intel"]["if"])

    def test_arm_fallback_does_not_wait_on_intel(self):
        self.assertNotIn("build-intel", self.dependency_closure("build-darwin-fallback"))
        self.assertIn("aarch64-apple-darwin", self.doc["darwin-fallback-plan"]["env"]["DARWIN_ONLY_TARGET"])

    def test_rc_scope_target_and_existing_job_names(self):
        self.assertIn("refs/heads/rc/", self.doc["build-intel"]["if"])
        self.assertIn("github.event_name != 'pull_request'", self.doc["build-intel"]["if"])
        self.assertEqual(self.doc["build-intel"]["with"]["target_set"], "macos-x86_64")
        self.assertIn("'macos-arm64'", self.doc["build"]["with"]["target_set"])
        self.assertEqual(self.doc["build-intel"]["name"], "build")
        self.assertEqual(self.doc["build-darwin-fallback-intel"]["name"], "build-darwin-fallback")
        self.assertEqual(self.doc["darwin-fallback-plan-intel"]["steps"], self.doc["darwin-fallback-plan"]["steps"])

    def test_shared_fallback_steps_use_the_calling_jobs_build_result(self):
        # The shared steps must not override the job-level BUILD_RESULT with
        # needs.build.result: Intel has no dependency on the ARM job.
        for planner, producer in (("darwin-fallback-plan", "build"),
                                  ("darwin-fallback-plan-intel", "build-intel")):
            job = self.doc[planner]
            self.assertEqual(job["env"]["BUILD_RESULT"], f"${{{{ needs.{producer}.result }}}}")
            for step in job["steps"]:
                self.assertNotIn("BUILD_RESULT", step.get("env", {}))

    def test_split_intel_preserves_the_rc_reserved_planner_route(self):
        for lane in ("build-intel", "build-darwin-fallback-intel"):
            self.assertIn("startsWith(github.ref, 'refs/heads/rc/')", self.doc[lane]["with"]["nightly_runner"])

    def test_publish_still_joins_all_architectures_and_cleanup_waits(self):
        for lane in ("build", "build-darwin-fallback", "build-intel", "build-darwin-fallback-intel", "build-linux"):
            self.assertIn(lane, self.dependency_closure("publish-tree"))
            self.assertIn(lane, self.dependency_closure("drop-build-artifacts"))
        publish = self.doc["publish"]["if"]
        for clause in ("needs.build-intel.result == 'success'", "needs.build-darwin-fallback-intel.result == 'success'",
                       "needs.darwin-fallback-plan-intel.outputs.recovered == 'true'", "needs.build-linux.result == 'success'"):
            self.assertIn(clause, publish)
        self.assertIn("cmux-tui-x86_64-apple-darwin", WORKFLOW.read_text(encoding="utf-8"))

    def test_rc_reuse_modes_keep_the_existing_single_caller(self):
        full = "needs.tree-preflight.outputs.rc_build_mode == 'full'"
        self.assertIn(full, self.doc["build-intel"]["if"])
        self.assertTrue(self.doc["build"]["with"]["target_set"].startswith("${{ needs.tree-preflight.outputs.rc_target_set || "))
        self.assertIn(full, self.doc["build"]["with"]["target_set"])
        self.assertIn(full, self.doc["darwin-fallback-plan"]["env"]["DARWIN_ONLY_TARGET"])
        for name in ("publish", "sentry-dsyms", "record-input-pass", "clear-linux-cross"):
            self.assertIn(full, self.doc[name]["if"])
        self.assertIn("rc_build_mode == 'reuse-universal' ||", self.doc["publish"]["if"])
        self.assertIn("rc_build_mode == 'x86_64-only'", self.doc["publish"]["if"])

    def plan(self, target, published, rc_mode="full"):
        step = next(s for s in self.doc["darwin-fallback-plan"]["steps"] if s.get("id") == "plan")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gh = root / "gh"
            gh.write_text('#!/bin/bash\nif [[ "$*" == *"/artifacts?"* ]]; then printf "%s\\n" "$ARTIFACT_NAMES"; fi\n')
            gh.chmod(0o755)
            output = root / "out"
            names = "\n".join(f"{kind}-{arch}" for arch in (*published, "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl")
                              for kind in ("cmux-tui", "cmux-relay", "chatmux-relay"))
            env = dict(os.environ, BUILD_RESULT="failure", BRANCH_PUSH="", RUN_ATTEMPT="2", RUN_ID="7",
                       REPOSITORY="example/test", GITHUB_OUTPUT=str(output), DARWIN_ONLY_TARGET=target, RC_BUILD_MODE=rc_mode,
                       CMUX_TUI_DARWIN_X86_64="1", ARTIFACT_NAMES=names)
            env["PATH"] = f"{tmp}:{env['PATH']}"
            subprocess.run(["bash", "-c", step["run"]], check=True, env=env, timeout=5, capture_output=True, text=True)
            return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_intel_failure_while_arm_is_still_absent_retries_only_intel(self):
        plan = self.plan("x86_64-apple-darwin", ())
        self.assertEqual(plan["target_set"], "macos-x86_64")
        self.assertEqual(plan["recovered"], "false")

    def test_present_intel_is_not_rebuilt_while_arm_is_still_absent(self):
        plan = self.plan("x86_64-apple-darwin", ("x86_64-apple-darwin",))
        self.assertEqual(plan["target_set"], "")
        self.assertEqual(plan["recovered"], "true")

    def test_x86_only_reuse_does_not_rebuild_arm(self):
        self.assertEqual(self.plan("x86_64-apple-darwin", (), "x86_64-only")["target_set"], "macos-x86_64")

    def test_arm_failure_does_not_rebuild_intel_and_legacy_still_recovers_both(self):
        self.assertEqual(self.plan("aarch64-apple-darwin", ())["target_set"], "macos-arm64")
        self.assertEqual(self.plan("", ())["target_set"], "macos")


if __name__ == "__main__":
    unittest.main()
