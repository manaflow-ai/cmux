#!/usr/bin/env python3
"""Guard: workflows never run `git config --global ... safe.directory`.

On packed elastic Linux runners, multiple workers share `/home/runner/.gitconfig`.
Running `git config --global --add safe.directory ...` races on `/home/runner/.gitconfig.lock`
and crashes with exit code 255 (`error: could not lock config file /home/runner/.gitconfig: File exists`)
or silently drops the setting when hidden behind `|| true`.

Use `GIT_CONFIG_COUNT=1`, `GIT_CONFIG_KEY_0=safe.directory`, `GIT_CONFIG_VALUE_0=...`
(in job/step `env:` or appended to `$GITHUB_ENV` / exported in the step) instead so git reads
`safe.directory` from the process environment without locking or mutating `~/.gitconfig`.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

import workflow_jobs  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
GIT_CONFIG_CMD = re.compile(r"\bgit\b.*\bconfig\b")
GLOBAL_FLAG = re.compile(r"(?:^|\s)--global\b")
SAFE_DIRECTORY_KEY = re.compile(r"\bsafe\.directory\b")


def is_global_safe_directory_line(line: str) -> bool:
    code = line.split("#", 1)[0]
    return bool(
        GIT_CONFIG_CMD.search(code)
        and GLOBAL_FLAG.search(code)
        and SAFE_DIRECTORY_KEY.search(code)
    )


def find_global_safe_directory_writes(workflow_dir: Path) -> list[str]:
    offenders: list[str] = []
    for path in sorted([*workflow_dir.glob("*.yml"), *workflow_dir.glob("*.yaml")]):
        doc = workflow_jobs.document(path)
        jobs = doc.get("jobs") or {}
        for job_name, job in jobs.items():
            if not isinstance(job, dict):
                continue
            for idx, step in enumerate(job.get("steps") or []):
                if not isinstance(step, dict):
                    continue
                run = step.get("run")
                if not isinstance(run, str) or "safe.directory" not in run:
                    continue
                for line in run.splitlines():
                    if is_global_safe_directory_line(line):
                        label = step.get("name") or f"step[{idx}]"
                        code = line.split("#", 1)[0].strip()
                        offenders.append(f"{path.relative_to(ROOT)} :: {job_name} :: {label}: {code}")
    return offenders


class WorkflowNoGlobalSafeDirectoryTest(unittest.TestCase):
    def test_no_workflow_mutates_global_gitconfig_for_safe_directory(self) -> None:
        offenders = find_global_safe_directory_writes(WORKFLOWS)
        self.assertEqual(
            offenders,
            [],
            "Use GIT_CONFIG_COUNT=1 / GIT_CONFIG_KEY_0=safe.directory / GIT_CONFIG_VALUE_0=... "
            "instead of `git config --global ... safe.directory` to avoid ~/.gitconfig.lock contention:\n  "
            + "\n  ".join(offenders),
        )

    def test_detector_is_order_independent_on_code_lines(self) -> None:
        self.assertTrue(is_global_safe_directory_line("git config --global --add safe.directory '*'"))
        self.assertTrue(is_global_safe_directory_line('git -C . config --global --add safe.directory "$GITHUB_WORKSPACE"'))
        self.assertTrue(is_global_safe_directory_line("git config --add safe.directory '*' --global"))
        self.assertFalse(is_global_safe_directory_line("# git config --global --add safe.directory '*'"))
        self.assertFalse(is_global_safe_directory_line("export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'"))
        self.assertFalse(is_global_safe_directory_line("git -c safe.directory='*' status"))

    def test_env_safe_directory_succeeds_even_when_global_gitconfig_lock_is_held(self) -> None:
        with tempfile.TemporaryDirectory(prefix="gitconfig-lock-test-") as tmp:
            home = Path(tmp)
            (home / ".gitconfig").write_text("", encoding="utf-8")
            (home / ".gitconfig.lock").write_text("held-by-sibling-worker\n", encoding="utf-8")

            base_env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(home),
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            contended = subprocess.run(
                ["git", "config", "--global", "--add", "safe.directory", "*"],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            self.assertEqual(contended.returncode, 255, contended.stderr)
            self.assertIn("could not lock config file", contended.stderr)

            for value in ("*", "/work/elastic/w12/work/cmux/cmux"):
                env = {
                    **base_env,
                    "GIT_CONFIG_COUNT": "1",
                    "GIT_CONFIG_KEY_0": "safe.directory",
                    "GIT_CONFIG_VALUE_0": value,
                }
                res = subprocess.run(
                    ["git", "config", "--get-all", "safe.directory"],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertIn(value, res.stdout.splitlines())


if __name__ == "__main__":
    unittest.main()
