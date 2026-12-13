#!/usr/bin/env python3
"""cmux-next-tip-test-compile.yml plan step: a dispatch's `base` input is kept.

A dispatch with `-f base=SHA` asks for the compile range SHA..HEAD. The plan step
used to check that base with a GitHub compare call; when the job's token budget
was spent the call failed, the base fell back to HEAD^1, the one-commit range
reached no test target, and the run reported "nothing to compile" (a skipped,
green-looking run that judged nothing). The step runs here, out of the workflow
file, with a `gh` that always fails.
"""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-tip-test-compile.yml"


def plan_script() -> str:
    """The `run: |` body of the step with `id: plan`, dedented."""
    lines = WORKFLOW.read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "id: plan")
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    indent = None
    body: list[str] = []
    for line in lines[run + 1:]:
        if line.strip() == "":
            body.append("")
            continue
        width = len(line) - len(line.lstrip())
        if indent is None:
            indent = width
        if width < indent:
            break
        body.append(line[indent:])
    return "\n".join(body) + "\n"


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class ForcedBaseTest(unittest.TestCase):
    def run_plan(self, *, forced_base: str) -> tuple[subprocess.CompletedProcess[str], dict[str, str], Path]:
        tmp = Path(tempfile.mkdtemp())
        repo = tmp / "repo"
        repo.mkdir()
        git(repo, "init", "-q")
        git(repo, "config", "user.email", "t@example.com")
        git(repo, "config", "user.name", "t")
        git(repo, "config", "uploadpack.allowAnySHA1InWant", "true")
        (repo / "scripts" / "ci").mkdir(parents=True)
        # The planner: one test target per changed file under Packages/.
        (repo / "scripts" / "ci" / "compile_test_plan.py").write_text(
            "import sys\n"
            "p = sys.argv[sys.argv.index('--changed-files') + 1]\n"
            "for f in open(p).read().split():\n"
            "    if f.startswith('Packages/'):\n"
            "        print(f)\n"
        )
        (repo / "README").write_text("0\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "root")
        base = git(repo, "rev-parse", "HEAD")
        (repo / "Packages").mkdir()
        (repo / "Packages" / "Thing.swift").write_text("let x = 1\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "swift change")
        (repo / "README").write_text("1\n")
        git(repo, "commit", "-qam", "docs change")
        head = git(repo, "rev-parse", "HEAD")
        git(repo, "remote", "add", "origin", str(repo))
        # GitHub refuses every call, as when the job's token budget is at 0.
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text("#!/usr/bin/env bash\necho 'gh: API rate limit exceeded' >&2\nexit 1\n")
        (bin_dir / "gh").chmod(0o755)
        out = tmp / "output"
        out.touch()
        env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "GH_TOKEN": "x",
            "GITHUB_REPOSITORY": "o/r",
            "GITHUB_OUTPUT": str(out),
            "GITHUB_STEP_SUMMARY": str(tmp / "summary"),
            "RUNNER_TEMP": str(tmp),
            "BEFORE": "",
            "FORCED_BASE": forced_base.replace("BASE", base),
            "BATCH_SHA": "",
            "HEAD_SHA": head,
        }
        proc = subprocess.run(["bash", "-c", plan_script()], cwd=repo, env=env, capture_output=True, text=True)
        outputs = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
        outputs["_base"] = base
        return proc, outputs, tmp

    def test_a_forced_base_is_kept_when_github_refuses_the_compare(self) -> None:
        proc, outputs, _ = self.run_plan(forced_base="BASE")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(outputs.get("base"), outputs["_base"])
        self.assertEqual(outputs.get("needed"), "true")

    def test_a_forced_all_plans_every_tracked_path(self) -> None:
        proc, outputs, _ = self.run_plan(forced_base="--all")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(outputs.get("base"), "--all")
        self.assertEqual(outputs.get("needed"), "true")


if __name__ == "__main__":
    unittest.main()
