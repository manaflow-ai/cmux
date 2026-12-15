#!/usr/bin/env python3
"""react-apps-check shards fail fast on a pull request: the first red shard cancels its siblings.

Leo, 2026-12-15: "accelerate our checks to fail fast and loud for stuff". On a pull request a shard goes red only on a
decisive gate (lint, format, source rules, a bundle build, an engine install, a missing result; a test red goes to
react-apps-base-check instead), and react-apps-check then fails whatever the other shards say. Over
2026-12-14T03..2026-12-15T03Z (controller timing feed, pull request jobs) the other shards kept testing after the red
for about 9,000 runner-minutes a day, 70% of all post-failure minutes in pull request runs. A push keeps every shard:
its verdicts are the base history.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).parents[1]
WORKFLOW = ROOT / ".github/workflows/ci-web.yml"


def strategy_fail_fast(job: str) -> str:
    text = WORKFLOW.read_text()
    start = re.search(rf"^  {re.escape(job)}:\n", text, re.M)
    assert start, job
    end = re.search(r"^  [a-z0-9-]+:\n", text[start.end():], re.M)
    body = text[start.end(): start.end() + end.start() if end else len(text)]
    found = re.search(r"^    strategy:\n      fail-fast: (.+)$", body, re.M)
    assert found, f"{job} has no strategy.fail-fast"
    return found.group(1).strip()


class ReactAppsShardFailFast(unittest.TestCase):
    def test_pull_request_shards_cancel_their_siblings_on_the_first_red(self):
        self.assertEqual(strategy_fail_fast("react-apps-check-shard"), "${{ github.event_name == 'pull_request' }}")


if __name__ == "__main__":
    unittest.main()
