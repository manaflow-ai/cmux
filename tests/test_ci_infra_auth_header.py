"""The cmux-infra overlay's git calls must send CI_INFRA_READ_TOKEN, not the job's token.

Nightly 48296630961 (2026-12-09): on the self-hosted Macs a step before it puts the job's GITHUB_TOKEN in
`http.https://github.com/.extraheader` through GIT_CONFIG_COUNT/KEY_n/VALUE_n (GITHUB_ENV). A URL-scoped header wins
over a plain `-c http.extraheader=...`, so `git ls-remote cmux-infra` sent the cmux-only job token and got
"Repository not found" (exit 128) in every Mac job, while Linux jobs (no such env) laid the scripts over.

git reads GIT_CONFIG_COUNT after -c (#78580, GIT_TRACE_CURL on git 2.56.1), so a -c reset of the URL-scoped key
does not drop the env's header. A step whose git calls bring their own token either drops the env config
(`export GIT_CONFIG_COUNT=0`, the overlay step) or sets its token on the URL-scoped key after a reset (the other
workflows, where the env carries no other header).
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GENERIC = re.compile(r"-c\s+[\"']?http\.extraheader=")
STEP = re.compile(r"^\s*- ")
DROPS_ENV_CONFIG = "export GIT_CONFIG_COUNT=0"


def workflow_files() -> list[Path]:
    gh = ROOT / ".github"
    return sorted(p for p in gh.rglob("*") if p.suffix in {".yml", ".yaml"})


def overlay_step(text: str) -> list[str]:
    """The lines of the anchored "Run cmux-infra's CI scripts" step."""
    lines = text.splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "- &ci-infra-scripts")
    indent = len(lines[start]) - len(lines[start].lstrip())
    end = next((j for j in range(start + 1, len(lines))
                if lines[j].strip() and len(lines[j]) - len(lines[j].lstrip()) <= indent), len(lines))
    return lines[start:end]


class CiInfraAuthHeaderTest(unittest.TestCase):
    def test_no_git_call_sends_a_plain_extraheader(self) -> None:
        hits = []
        for path in workflow_files():
            dropped = False
            for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if STEP.match(line):
                    dropped = False
                if DROPS_ENV_CONFIG in line:
                    dropped = True
                if GENERIC.search(line) and not dropped:
                    hits.append(f"{path.relative_to(ROOT)}:{n}")
        self.assertEqual(hits, [], "a URL-scoped job-token header in the env shadows these; use "
                         "`-c http.https://github.com/.extraheader= -c \"http.https://github.com/.extraheader=$auth\"`, "
                         "or `export GIT_CONFIG_COUNT=0` earlier in the step")

    def test_the_overlay_drops_the_env_header_before_its_git_calls(self) -> None:
        step = overlay_step((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))
        drop = next((i for i, line in enumerate(step) if DROPS_ENV_CONFIG in line), None)
        self.assertIsNotNone(drop, "the overlay step must export GIT_CONFIG_COUNT=0 before its git calls")
        calls = [i for i, line in enumerate(step) if "$auth" in line and "git " in line and "lowSpeedLimit" in line]
        self.assertGreaterEqual(len(calls), 2)
        for i in calls:
            with self.subTest(line=step[i].strip()):
                self.assertGreater(i, drop)


if __name__ == "__main__":
    unittest.main()
