#!/usr/bin/env python3
"""nightly-next decide uses the live feed as its publication source of truth."""
from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DECIDE = ROOT / "scripts/ci/nightly-steps/decide.cjs"
HARNESS = r"""
const fs = require('fs');
const [,, file, feedSource, releaseSource] = process.argv;
const outputs = {};
const core = {
  setOutput: (k, v) => { outputs[k] = String(v); },
  notice: (m) => { outputs.__notice = String(m); },
  warning: (m) => { outputs.__warning = String(m); },
  info: () => {}, debug: () => {}, error: () => {}, setFailed: (m) => { outputs.__failed = String(m); },
  summary: new Proxy({}, { get: (t, p) => (p === 'write' ? async () => {} : p === 'then' ? undefined : function () { return core.summary; }) }),
};
const fail = async () => { const e = new Error('stub: no GitHub'); e.status = 404; throw e; };
const github = {
  rest: {
    git: { getRef: fail },
    repos: { getReleaseByTag: async () => ({ data: { body: `<!-- cmux-published-sha: ${releaseSource} -->` }}) },
  },
  request: fail, paginate: async () => [], graphql: fail,
};
const context = { ref: 'refs/heads/nightly-next', eventName: 'push', sha: feedSource,
  repo: { owner: 'o', repo: 'r' }, payload: {}, runId: 1, runAttempt: 1 };
const exec = {
  getExecOutput: async (command, args) => {
    if (args[0] === 'scripts/ci/nightly-publication-marker.py') return { exitCode: 0, stdout: `${releaseSource}\n`, stderr: '' };
    if (args[0] === 'scripts/ci/nightly_version.py') {
      if (feedSource === 'fail') return { exitCode: 1, stdout: '', stderr: 'feed unavailable' };
      return { exitCode: 0, stdout: `${feedSource}\n`, stderr: '' };
    }
    return { exitCode: 1, stdout: '', stderr: '' };
  },
  exec: async () => 1,
};
process.env.NIGHTLY_NEXT_FEED_BASE = 'https://feed.example/nightly-next';
require(file)({ require, __original_require__: require, github, octokit: github, getOctokit: () => github,
  context, core, exec, glob: {}, io: {} }).then(() => console.log(JSON.stringify(outputs)), (e) => {
  console.log(JSON.stringify({ ...outputs, __threw: String(e) }));
});
""";


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class DecidePublishedSourceTests(unittest.TestCase):
    def run_decide(self, feed_source: str, release_source: str) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            harness = Path(tmp) / "harness.js"
            harness.write_text(HARNESS, encoding="utf-8")
            result = subprocess.run(
                ["node", str(harness), str(DECIDE), feed_source, release_source],
                capture_output=True,
                text=True,
                check=True,
                timeout=120,
                stdin=subprocess.DEVNULL,
            )
        output = json.loads(result.stdout.strip().splitlines()[-1])
        self.assertNotIn("__threw", output, output)
        self.assertNotIn("__failed", output, output)
        return output

    def test_live_feed_source_overrides_stale_release_marker(self) -> None:
        source = "a" * 40
        output = self.run_decide(source, "b" * 40)
        self.assertEqual(output["published_sha"], source)
        self.assertEqual(output["should_build"], "false")
        self.assertIn(source, output["__notice"])
        self.assertEqual(output["decision_reason"], output["__notice"])

    def test_release_marker_remains_fallback_when_feed_read_fails(self) -> None:
        source = "b" * 40
        output = self.run_decide("fail", source)
        self.assertEqual(output["published_sha"], source)
        self.assertIn("release marker", output["__warning"])


if __name__ == "__main__":
    unittest.main()
