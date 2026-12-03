#!/usr/bin/env python3
"""The nightly failure issue names the pull requests that likely broke the build.

Leo, 2026-11-30: "all these nightlies breaking i hope we have better compilable/buildable checkers" and
"Ok so simply figure out how to prevent". The report listed failed jobs only. Run 46557554552 failed at
"Bundle the cmux-tui client" after #70486; scripts/ci/nightly-steps/nightly-suspects.cjs reads the range
from the channel's release tag (the last published build) to the failed head and the run's failed steps,
and lists the range's pull requests, the ones touching the failed step's inputs first.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODULE = ROOT / "scripts/ci/nightly-steps/nightly-suspects.cjs"
REPORTER = ROOT / "scripts/ci/nightly-steps/report-nightly-failure.cjs"

HARNESS = r"""
const m = require(process.argv[1]);
const fx = JSON.parse(process.argv[2]);
const calls = [];
const github = {
  paginate: async () => { if (fx.jobsThrow) throw new Error('jobs down'); return fx.jobs; },
  rest: {
    actions: { listJobsForWorkflowRun: 'x' },
    git: {
      getRef: async ({ ref }) => { calls.push(`ref ${ref}`); if (fx.hang) return new Promise(() => {}); if (fx.refThrow) throw new Error('no tag'); return { data: { object: { sha: fx.base, type: 'commit' } } }; },
      getTag: async () => { throw new Error('unused'); },
    },
    repos: {
      compareCommitsWithBasehead: async ({ basehead, page }) => { calls.push(`compare ${basehead} ${page}`); return { data: { total_commits: fx.commits.length, commits: page === 1 ? fx.commits : [] } }; },
      getCommit: async ({ ref }) => { calls.push(`commit ${ref}`); return { data: { files: (fx.files[ref] || []).map((filename) => ({ filename })) } }; },
    },
  },
};
const warnings = [];
const core = { warning: (w) => warnings.push(w) };
m.suspects({ github, core, owner: 'o', repo: 'r', runId: 1, baseTag: 'nightly-next', head: fx.head, repoUrl: 'https://github.com/o/r', budgetMs: fx.budgetMs })
  .then((text) => console.log(JSON.stringify({ text, calls, warnings, kinds: fx.names.map(m.stepKind) })));
"""

STEP_NAMES = [
    "Bundle the cmux-tui client",
    "Build the web bundles (cmux-next)",
    "Generate the third-party notices",
    "Bundle the OptChat Chief and the iPhone host",
    "Launch smoke gate",
    "Compile the Release app",
    "Upload the dSYMs",
]


def commit(sha: str, subject: str, login: str, parents: int = 1) -> dict:
    return {"sha": sha * 40, "commit": {"message": subject + "\n\nbody"}, "author": {"login": login}, "parents": [{}] * parents}


def run(fx: dict) -> dict:
    node = shutil.which("node")
    if not node:
        raise unittest.SkipTest("node is not installed")
    fx.setdefault("names", STEP_NAMES)
    out = subprocess.run([node, "-e", HARNESS, str(MODULE), json.dumps(fx)], check=True, capture_output=True, text=True, timeout=60)
    return json.loads(out.stdout)


class NightlySuspects(unittest.TestCase):
    def fixture(self, **over) -> dict:
        fx = {
            "base": "b" * 40,
            "head": "h" * 40,
            "jobs": [
                {"name": "nightly-next-one", "conclusion": "failure", "steps": [
                    {"name": "Checkout", "conclusion": "success"},
                    {"name": "Bundle the cmux-tui client", "conclusion": "failure"},
                ]},
                {"name": "publish", "conclusion": "skipped", "steps": []},
            ],
            "commits": [
                commit("1", "acpmux: fork a live chat (#70486)", "alice"),
                commit("2", "webviews: a new chip (#70445)", "bob"),
                commit("3", "Merge train car", "train", parents=2),
                commit("4", "docs: a note (#70500)", "carol"),
            ],
            "files": {
                "1" * 40: ["cmux-tui/crates/acpmux/src/identify.rs", "plans/cmux-next/daemon-capabilities.json"],
                "2" * 40: ["webviews/src/chip.tsx"],
                "4" * 40: ["docs/x.md"],
            },
        }
        fx.update(over)
        return fx

    def test_step_kinds(self) -> None:
        kinds = run(self.fixture())["kinds"]
        self.assertEqual(kinds, ["cmux-tui client", "web bundles", "notices", "iPhone host", "launch", "Release compile", None])

    def test_the_culprit_is_named_first(self) -> None:
        out = run(self.fixture())
        text = out["text"]
        self.assertIn("Failed steps: nightly-next-one / Bundle the cmux-tui client.", text)
        self.assertIn("ref tags/nightly-next", out["calls"], "the tag is read as a tag, never the same-named branch")
        self.assertIn(f"compare {'b' * 40}...{'h' * 40} 1", out["calls"])
        likely, _, rest = text.partition("Also in the range:")
        self.assertIn("Likely culprits (they change the inputs of cmux-tui client)", likely)
        self.assertIn("- #70486 acpmux: fork a live chat by alice (touches cmux-tui client inputs)", likely)
        self.assertNotIn("#70445", likely)
        self.assertLess(rest.index("#70500"), rest.index("#70445"), "newest first")
        self.assertNotIn("Merge train car", text, "a train merge is not a change of its own")

    def test_no_kind_lists_the_range_without_reading_files(self) -> None:
        fx = self.fixture(jobs=[{"name": "upload", "conclusion": "failure", "steps": [{"name": "Upload the dSYMs", "conclusion": "failure"}]}])
        out = run(fx)
        self.assertIn("In the range, newest first:", out["text"])
        self.assertFalse([c for c in out["calls"] if c.startswith("commit ")], "no per-commit reads without a kind")

    def test_no_matching_change_says_infrastructure(self) -> None:
        fx = self.fixture()
        fx["files"] = {k: ["docs/x.md"] for k in fx["files"]}
        self.assertIn("an infrastructure failure is likely", run(fx)["text"])

    def test_failures_never_stop_the_report(self) -> None:
        out = run(self.fixture(refThrow=True))
        self.assertEqual(out["text"], "")
        self.assertTrue(any("no tag" in w for w in out["warnings"]))
        out = run(self.fixture(jobsThrow=True))
        self.assertIn("In the range, newest first:", out["text"])

    def test_a_slow_github_never_holds_the_report(self) -> None:
        out = run(self.fixture(hang=True, budgetMs=300))
        self.assertEqual(out["text"], "")
        self.assertTrue(any("the report goes without them" in w for w in out["warnings"]))

    def test_head_equal_to_base_names_nothing(self) -> None:
        self.assertEqual(run(self.fixture(head="b" * 40))["text"], "")

    def test_the_reporter_uses_it(self) -> None:
        src = REPORTER.read_text()
        self.assertIn("require('./nightly-suspects.cjs').suspects(", src)
        self.assertIn("baseTag: process.env.CHANNEL_RELEASE_TAG", src)


if __name__ == "__main__":
    unittest.main()
