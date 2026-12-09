"""The cmux-infra overlay's git calls must send CI_INFRA_READ_TOKEN, not the job's token.

Nightly 48296630961 (2026-12-09): on the self-hosted Macs a step before it puts the job's GITHUB_TOKEN in
`http.https://github.com/.extraheader` through GIT_CONFIG_KEY_n (GITHUB_ENV). A URL-scoped header wins over a
plain `-c http.extraheader=...`, so `git ls-remote cmux-infra` sent the cmux-only job token and got
"Repository not found" (exit 128) in every Mac job, while Linux jobs (no such env) laid the scripts over. Each
such call resets the URL-scoped key and then sets its own token on that same key.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GENERIC = re.compile(r"-c\s+[\"']?http\.extraheader=")
RESET = "-c http.https://github.com/.extraheader= "


def workflow_files() -> list[Path]:
    gh = ROOT / ".github"
    return sorted(p for p in gh.rglob("*") if p.suffix in {".yml", ".yaml"})


class CiInfraAuthHeaderTest(unittest.TestCase):
    def test_no_git_call_sends_a_plain_extraheader(self) -> None:
        hits = []
        for path in workflow_files():
            for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                if GENERIC.search(line):
                    hits.append(f"{path.relative_to(ROOT)}:{n}")
        self.assertEqual(hits, [], "a URL-scoped job-token header in the env shadows these; use "
                         "`-c http.https://github.com/.extraheader= -c \"http.https://github.com/.extraheader=$auth\"`")

    def test_ci_infra_git_calls_reset_the_url_scoped_header(self) -> None:
        text = (ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")
        calls = [line for line in text.splitlines() if "CI_INFRA" not in line and "$auth" in line
                 and "git " in line and "cmux-infra" not in line and "extraheader" in line]
        infra = [line for line in calls if "lowSpeedLimit" in line]
        self.assertGreaterEqual(len(infra), 2)
        for line in infra:
            with self.subTest(line=line.strip()):
                self.assertIn(RESET + '-c "http.https://github.com/.extraheader=$auth"', line)


if __name__ == "__main__":
    unittest.main()
