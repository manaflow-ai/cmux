#!/usr/bin/env python3
"""report-nightly-failure.cjs: one comment per distinct cause on the open incident, never a stream of repeats.

Before: every failed nightly-next run commented on the open `nightly-next-failure` issue (4 identical macOS-matrix
disk-floor comments on 2026-12-03, runs 47214399749, 47222493715, 47225896809, 47231628853).
"""
from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REPORT = ROOT / "scripts/ci/nightly-steps/report-nightly-failure.cjs"

HARNESS = r"""
const report = require(process.argv[1]);
const comments = [];
const log = 'x'.repeat(29) + "macOS 27's image needs about 43 GB: fetching it would take the host under its 100 GB floor\n";
const github = {
  hook: { wrap() {} },
  paginate: async (fn, args) => fn(args),
  rest: {
    actions: {
      listJobsForWorkflowRun: () => [{ id: 1, name: 'macos-matrix-nightly', conclusion: 'failure', started_at: '1',
        steps: [{ name: 'Check every supported macOS, one at a time', conclusion: 'failure' }] }],
      downloadJobLogsForWorkflowRun: async () => ({ data: log }),
    },
    issues: {
      getLabel: async () => ({}), createLabel: async () => ({}),
      listForRepo: async () => ({ data: [{ number: 9 }] }),
      listComments: () => comments.map((body) => ({ body })),
      createComment: async ({ body }) => { comments.push(body); },
      create: async () => ({}), addLabels: async () => ({}),
    },
    repos: {
      getReleaseByTag: async () => ({ data: { assets: [{ name: 'cmux-nightly-next-macos-arm64-1.dmg', updated_at: '2026-12-03T19:55:32Z' }] } }),
      getBranch: async () => ({ data: { commit: { commit: { committer: { date: '2026-12-04T02:00:00Z' } } } } }),
    },
    git: { getRef: async () => ({ data: { object: { sha: 'x' } } }) },
  },
};
const core = { info() {}, warning() {}, notice() {} };
const context = { repo: { owner: 'o', repo: 'r' }, serverUrl: 'https://github.com', runId: 5 };
Object.assign(process.env, { RESULTS: JSON.stringify({ 'macos-matrix-nightly': { result: 'failure' } }),
  CHANNEL_RELEASE_TAG: 'nightly-next', CHANNEL_APP_NAME: 'cmux NIGHTLY', REF_NAME: 'nightly-next', HEAD_SHA: 'h', TIP_SHA: 'h', TAG_STATUS: 'stale' === 'x' ? '' : '' });
(async () => {
  await report({ github, context, core });
  await report({ github, context, core });
  console.log(JSON.stringify(comments));
})().catch((e) => { console.error(e); process.exit(1); });
"""


@unittest.skipUnless(shutil.which("node"), "needs node")
class ReportCauseTest(unittest.TestCase):
    def test_stale_pin_lines_the_build_repinned_past_are_not_the_cause(self) -> None:
        """Run 47262057604: the stale-in-pin lines came before the build linked its own FFI release; the failure was
        the Swift compile error after it (the #72807 revert), a product cause."""
        if not shutil.which("node"):
            self.skipTest("node is not installed")
        script = (
            "const c = require(process.argv[1]); const st = '2026-12-04T03:55:00.0000000Z ';"
            "const log = ['red: A.swift: stale-in-pin op x', 'app-ffi-op-pin: ok: all 507',"
            " '/x.swift:63:17: error: nonisolated deinitializer'].map((l) => st + l).join('\\n');"
            "const e = c.errorLines(log);"
            "console.log(JSON.stringify([e, c.classify('nightly-next-one', 'Build nightly app (Release)', e.join('\\n'))]));"
        )
        out = subprocess.run(["node", "-e", script, str(ROOT / "scripts/ci/nightly-steps/nightly-cause.cjs")],
                             capture_output=True, text=True, check=True).stdout
        lines, klass = json.loads(out)
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("nonisolated", lines[0])
        self.assertEqual(klass, "product")

    def test_the_same_cause_is_reported_once_with_its_class_and_staleness(self) -> None:
        suspects = ROOT / "scripts/ci/nightly-steps/nightly-suspects.cjs"
        self.assertTrue(suspects.exists())
        run = subprocess.run(["node", "-e", HARNESS.replace("require(process.argv[1])", f"require({json.dumps(str(REPORT))})")
                              .replace("const github = {", "require('module')._cache[" + json.dumps(str(suspects)) +
                                       "] = { exports: { suspects: async () => '' } };\nconst github = {")],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        comments = json.loads(run.stdout.strip().splitlines()[-1])
        self.assertEqual(len(comments), 1, "a second run with the same cause adds no comment")
        self.assertIn("gate-infra", comments[0])
        self.assertIn("behind feat-cmux-next", comments[0])
        self.assertIn("<!-- nightly-cause: gate-infra|macos-matrix-nightly|", comments[0])


if __name__ == "__main__":
    unittest.main()
