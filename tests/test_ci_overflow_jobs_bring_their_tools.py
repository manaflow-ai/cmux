#!/usr/bin/env python3
"""A job that can overflow off our runners brings bun and uv itself, or checks for them first.

Owned Linux runners (cmux-linux, cmux-need-*) have bun and uv from their image. An overflow VM (CI_OVERFLOW_LINUX,
CI_GATE_LINUX, RUNNER_POOLS overflow_*, a literal blacksmith-/nscloud- label) has neither. On 2026-12-15, land gates
moved to blacksmith-8vcpu-ubuntu-2404 failed "bun is required to execute the decide job harness" (cmuxterm-hq run
49565480803; the hq twin is cmuxterm-hq tests/test_overflow_jobs_bring_their_tools.py). cmux#84490 routes more
jobs to those labels.

Rule: in a job whose runs-on can name an overflow label, a step that runs bun/bunx or uv/uvx comes after one
that provides it (oven-sh/setup-bun, astral-sh/setup-uv, scripts/ci/toolchain-r2.sh restore bun, a pip install
of uv), or the step checks for it itself (`command -v bun`, `type uv`). Comment lines, echo/printf text and
quoted strings are not calls.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOWS = ROOT / ".github" / "workflows"
OVERFLOW = re.compile(r"CI_OVERFLOW_LINUX|CI_GATE_LINUX|\boverflow_[a-z_]+|blacksmith-\d+vcpu-ubuntu|nscloud-ubuntu")
CALL = re.compile(r"(?:^|[\s;|&(`])(bun|bunx|uv|uvx)(?=\s|$)")
TEXT_LINE = re.compile(r"^\s*(#|echo\b|printf\b)")
QUOTED = re.compile(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"")


def provides(step: dict) -> set[str]:
    uses, run = str(step.get("uses", "")), str(step.get("run", ""))
    got = set()
    if "setup-bun" in uses or re.search(r"toolchain-r2\.sh\"?\s+restore\s+bun|bun\.sh/install|oven-sh/bun/releases", run):
        got.add("bun")
    if "setup-uv" in uses or re.search(r"pip\S*\s+install\b.*\buv\b|astral\.sh/uv|astral-sh/uv/releases", run):
        got.add("uv")
    if "provide-image-tools.sh" in run:
        got |= {"bun", "uv"}
    return got


def unprovided_calls(job: dict) -> list[str]:
    provided: set[str] = set()
    bad = []
    for step in job.get("steps") or []:
        if not isinstance(step, dict):
            continue
        provided |= provides(step)
        run = str(step.get("run", ""))
        checked = {t for t in ("bun", "uv") if re.search(rf"(command -v|type|which)\s+{t}x?\b", run)}
        for line in run.splitlines():
            if TEXT_LINE.match(line):
                continue
            for m in CALL.finditer(QUOTED.sub("''", line)):
                tool = m.group(1).rstrip("x")
                if tool not in provided and tool not in checked:
                    bad.append(f"step {step.get('name') or line.strip()[:60]!r} runs {tool}")
    return bad


def overflow_jobs():
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = yaml.load(path.read_text(), Loader=yaml.BaseLoader) or {}
        for name, job in (doc.get("jobs") or {}).items():
            if isinstance(job, dict) and OVERFLOW.search(workflow_jobs.runs_on(job)):
                yield path.name, name, job


class OverflowJobsBringTheirTools(unittest.TestCase):
    def test_every_overflow_job_provides_or_checks_bun_and_uv_before_running_them(self) -> None:
        bad = [f"{wf} job {name}: {why}" for wf, name, job in overflow_jobs() for why in unprovided_calls(job)]
        self.assertEqual(bad, [], "an overflow VM has no bun or uv; add oven-sh/setup-bun or astral-sh/setup-uv "
                         "before the step, or check with `command -v`:\n" + "\n".join(bad))

    def test_the_rule_catches_an_unprovided_call_and_passes_a_provided_one(self) -> None:
        bare = {"steps": [{"name": "t", "run": "bun test x\n"}]}
        self.assertEqual(unprovided_calls(bare), ["step 't' runs bun"])
        setup = {"steps": [{"uses": "oven-sh/setup-bun@abc"}, {"name": "t", "run": "bun test x\n"}]}
        self.assertEqual(unprovided_calls(setup), [])
        checked = {"steps": [{"name": "t", "run": "if command -v uv >/dev/null; then uv venv v; fi\n"}]}
        self.assertEqual(unprovided_calls(checked), [])
        text = {"steps": [{"name": "t", "run": "echo 'then bun run codegen'\n# uv sync\n"}]}
        self.assertEqual(unprovided_calls(text), [])
        quoted = {"steps": [{"name": "t", "run": "print('true' if ' bun ' in c else \"false bun \")\n"}]}
        self.assertEqual(unprovided_calls(quoted), [])
        late = {"steps": [{"name": "t", "run": "uvx ruff\n"}, {"uses": "astral-sh/setup-uv@abc"}]}
        self.assertEqual(unprovided_calls(late), ["step 't' runs uv"])


if __name__ == "__main__":
    sys.exit(unittest.main())
