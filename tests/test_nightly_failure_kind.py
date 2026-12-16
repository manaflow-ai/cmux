#!/usr/bin/env python3
"""nightly-cause.cjs kindOf: the failure class a failed nightly run's summary names first.

Leo, 2026-12-15: "maybe preempt some other fialure modes too ... accelerate our checks to fail fast and loud". The rows
are real first-failure signatures of failed nightly.yml runs, 2026-12-12..15 (cmux run ids in comments). Before: the
run page named no class, and the issue said only "infra" for a lost runner, a full disk and a dead npm proxy alike.
"""
from __future__ import annotations

import json
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CAUSE = ROOT / "scripts/ci/nightly-steps/nightly-cause.cjs"
REPORT = ROOT / "scripts/ci/nightly-steps/report-nightly-failure.cjs"

ROWS = [
    # (job, step, error text, kind)
    ("nightly webview checks before the signer", "",  # 49464789835
     "The self-hosted runner lost communication with the server. Verify the machine is running", "runner-lost"),
    ("pack-nightly-dmg-kit", "Pack create-dmg for the signer", "npm error   code: 'ECONNREFUSED',", "npm-proxy"),  # 49467070692
    ("nightly-next-build", "Build the web bundles (cmux-next)",  # 48917122389
     "Unable to flush stdout: No space left on device", "disk-full"),
    ("nightly-next-one", "Notarize app ticket through final DMG",  # 48981756705
     "Building the DMG failed. Error: Command failed: hdiutil create /x.dmg -ov -fs APFS", "create-dmg"),
    ("nightly-next-one", "Notarize app ticket through final DMG",  # 49069364278
     "The action 'Notarize app ticket through final DMG' has timed out after 130 minutes.", "notarization"),
    ("nightly-next-one", "Refuse stray processes before the Sparkle key",  # 48959485198
     "5 process(es) of this job outlived their step and would run beside the secrets", "signing-keychain"),
    ("nightly-next-one", "Set up runner",  # 49061041681
     "glaeda-cmux-runner-hook: refused: capacity: 12 of 14 units free; (SIGNING_PACK)", "signing-keychain"),
    ("runner-preflight", "Use local cmux-infra scripts/ci (zero network)",  # 49100381390
     "bash: scripts/ci/nightly-steps/use-local-cmux-infra.sh: No such file or directory", "tooling-skew"),
    ("nightly-next-one", "Publish the language packs",  # 49197255703
     "curl: (56) The requested URL returned error: 404", "tooling-skew"),
    ("nightly-next-build", "Build nightly app (Release)",  # 49036672548
     "cef_bind_internal.h:1470:11: error: static assertion failed", "tip-compile-red"),
    ("nightly-next-build", "Bundle the OptChat Chief and the iPhone host",  # 49052704281
     "error: could not compile `optchat-chief` (lib) due to 1 previous error", "tip-compile-red"),
    ("nightly-next-one", "Set up job",  # 49306324606
     "Action 'https://codeload.github.com/actions/cache/tar.gz/27d5' download has timed out.", "github-infra"),
    ("macos-matrix-nightly leg 26 (primary)", "Check this macOS on this host",  # 49172065872
     "macOS 26 (26.6.2) failed browser; the build is not published", "macos-matrix-red"),
    ("resolve-nightly-cmux-tui-client", "Leave the build slot to a newer nightly-next push",  # 48943401197
     "run 48940324057 still building e900 after 30 min; the feed does not hold it", "superseded"),
    ("nightly-next-one", "Codesign apps", "published-chromium did not finish within 300 s", "signing-keychain"),  # 49151035906
    ("decide", "Decide whether a nightly build is needed", "something new", "other"),
]

HARNESS = r"""
const report = require(process.argv[1]);
const written = []; const errors = [];
const github = {
  hook: { wrap() {} },
  paginate: async (fn, args) => fn(args),
  rest: {
    actions: {
      listJobsForWorkflowRun: () => [{ id: 1, name: 'nightly webview checks before the signer', conclusion: 'failure',
        started_at: '1', runner_name: 'sample-runner-1', steps: [
          { name: 'Set up job', conclusion: 'success', started_at: '1', completed_at: '2' },
          { name: 'Webview checks on the tip commit', conclusion: null, started_at: '2', completed_at: null }] }],
      downloadJobLogsForWorkflowRun: async () => { throw Object.assign(new Error('gone'), { status: 404 }); },
    },
    checks: { listAnnotations: async () => { throw Object.assign(new Error('Resource not accessible by integration'), { status: 403 }); } },
    issues: {
      getLabel: async () => ({}), createLabel: async () => ({}),
      listForRepo: async () => ({ data: [] }), listComments: () => [],
      createComment: async () => ({}), create: async ({ body }) => { written.push(body); }, addLabels: async () => ({}),
    },
    repos: {
      getReleaseByTag: async () => { throw new Error('x'); }, getBranch: async () => { throw new Error('x'); },
    },
    git: { getRef: async () => ({ data: { object: { sha: 'x' } } }) },
  },
};
const summary = { text: '', addRaw(t) { this.text += t; return this; }, async write() { written.push(this.text); } };
const core = { info() {}, warning() {}, notice() {}, error(m, o) { errors.push([m, o && o.title]); }, summary };
const context = { repo: { owner: 'o', repo: 'r' }, serverUrl: 'https://github.com', runId: 5 };
Object.assign(process.env, { RESULTS: JSON.stringify({ 'nightly-next-one': { result: 'failure' } }),
  CHANNEL_RELEASE_TAG: 'nightly-next', CHANNEL_APP_NAME: 'cmux NIGHTLY', REF_NAME: 'nightly-next', HEAD_SHA: 'h', TIP_SHA: 'h' });
(async () => {
  await report({ github, context, core });
  console.log(JSON.stringify({ written, errors }));
})().catch((e) => { console.error(e); process.exit(1); });
"""


@unittest.skipUnless(shutil.which("node"), "needs node")
class NightlyFailureKindTest(unittest.TestCase):
    def test_each_seen_failure_names_its_class(self) -> None:
        script = (f"const c = require({json.dumps(str(CAUSE))});"
                  f"const rows = {json.dumps([r[:3] for r in ROWS])};"
                  "console.log(JSON.stringify(rows.map(([j, s, t]) => c.kindOf(j, s, t))));")
        run = subprocess.run(["node", "-e", script], capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(json.loads(run.stdout), [r[3] for r in ROWS])

    def test_the_run_summary_and_an_error_name_the_class_of_a_lost_runner(self) -> None:
        suspects = ROOT / "scripts/ci/nightly-steps/nightly-suspects.cjs"
        run = subprocess.run(["node", "-e", HARNESS.replace("require(process.argv[1])", f"require({json.dumps(str(REPORT))})")
                              .replace("const github = {", "require('module')._cache[" + json.dumps(str(suspects)) +
                                       "] = { exports: { suspects: async () => '' } };\nconst github = {")],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        out = json.loads(run.stdout.strip().splitlines()[-1])
        self.assertTrue(out["written"][0].startswith("## cmux NIGHTLY failed: runner-lost"), out["written"])
        self.assertEqual(out["errors"][0][1], "nightly runner-lost")
        self.assertIn("lost communication", out["errors"][0][0])
        self.assertIn("Cause: **runner-lost** (infra)", out["written"][1])


if __name__ == "__main__":
    unittest.main()
