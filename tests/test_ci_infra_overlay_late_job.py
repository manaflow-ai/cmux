"""nightly.yml's cmux-infra overlay step (&ci-infra-scripts) never stops a job on a refused CI_INFRA_READ_TOKEN.

CI_INFRA_READ_TOKEN is a 1 h App token the key home pushes. Jobs that start late in their run (retry-nightly-next,
report-nightly-failure, shadow-release-publisher: about 50 min after decide) read it expired, and every one of them
failed with "fatal: could not read Username for 'https://github.com'" then "could not resolve cmux-infra
refs/heads/ci-stable" (run 48409134344, six jobs on two hosts). The step now names the refusal and lays the same tree
from cmux's public ci-infra/stable branch (cmux-infra publish_stable.py, which carries .cmux-infra-sha), over the job's
own token. Pattern page: cmuxterm-hq docs/handbook/pre-minted-token-expires-before-a-late-job.md.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

NIGHTLY = Path(__file__).resolve().parents[1] / ".github" / "workflows" / "nightly.yml"


def overlay_body() -> str:
    text = NIGHTLY.read_text()
    start = text.index("- &ci-infra-scripts")
    run = text.index("run: |\n", start)
    end = text.index("scripts/ci laid over $n checkout(s)", run)
    return text[run:end]


class LateJobOverlay(unittest.TestCase):
    def setUp(self) -> None:
        self.body = overlay_body()

    def test_no_git_call_waits_on_a_username_prompt(self) -> None:
        self.assertIn("export GIT_TERMINAL_PROMPT=0", self.body)

    def test_a_refused_token_takes_the_public_route_not_a_bare_failure(self) -> None:
        self.assertNotIn('fail "could not resolve cmux-infra $ref"', self.body)
        self.assertNotIn('fail "no CI_INFRA_READ_TOKEN', self.body)
        self.assertNotIn('fail "fetching cmux-infra $sha failed"', self.body)
        self.assertIn('public_route "$(refused "$work/lsr.err")"', self.body)
        self.assertIn('public_route "no CI_INFRA_READ_TOKEN', self.body)
        self.assertIn('public_route "fetching cmux-infra $sha failed"', self.body)

    def test_the_refusal_is_named(self) -> None:
        self.assertRegex(self.body, r"could not read Username\|")
        self.assertIn("github.com refused CI_INFRA_READ_TOKEN (expired", self.body)

    def test_the_public_route_is_cmux_own_published_branch_never_a_pull_requests(self) -> None:
        self.assertIn("https://github.com/manaflow-ai/cmux.git", self.body)
        self.assertIn("origin refs/heads/ci-infra/stable", self.body)
        self.assertIn(".cmux-infra-sha", self.body)
        self.assertNotRegex(self.body, r"github\.(head_ref|event\.pull_request)")
        # The public route serves ci-stable only; a frozen sha stays cmux-infra's.
        self.assertIn('[ "$ref" = refs/heads/ci-stable ] || fail', self.body)
        # It runs on the job's own git config, never CI_INFRA_READ_TOKEN.
        public = self.body[self.body.index("public_route() {"):self.body.index("refused() {")]
        self.assertNotIn("$auth", public)
        self.assertIn("GIT_CONFIG_COUNT=$job_git_count", public)


if __name__ == "__main__":
    unittest.main()
