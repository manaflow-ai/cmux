#!/usr/bin/env python3
"""Detector: nightly.yml retry-nightly-next's "Ask the push group for the newest head" never waits out a spent API hour.

Run 48514857455 (2026-12-10): the step sat 44 min in gh_budget_wait.sh's reset wait for one `gh api .../git/ref`
read while NIGHTLY had no publisher. Branch heads now come from git ls-remote (no API quota), the API read is a
no-wait fallback, and the gh calls left wait at most RETRY_GH_WAIT_SECONDS (300 s) in all.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/retry-ask-push-group.sh"
HEAD = "a" * 40
OLD = "b" * 40


class AskPushGroupQuota(unittest.TestCase):
    def run_script(self, ls_remote_ok: bool) -> tuple[subprocess.CompletedProcess, str, float]:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            log = Path(tmp) / "calls"
            real_git = subprocess.run(["bash", "-c", "command -v git"], capture_output=True, text=True,
                                      stdin=subprocess.DEVNULL, timeout=30).stdout.strip()
            (bin_dir / "git").write_text(
                "#!/bin/bash\n"
                f'echo "git $*" >> "{log}"\n'
                'for a; do if [ "$a" = ls-remote ]; then\n'
                + (f'  printf "{HEAD}\\t%s\\n" "${{@: -1}}"; exit 0\n' if ls_remote_ok else "  exit 128\n")
                + f"fi; done\nexec {real_git} \"$@\"\n"
            )
            # A spent hour: every gh call would block in gh_budget_wait.sh; here it records its budget and hangs.
            (bin_dir / "gh").write_text(
                "#!/bin/bash\n"
                f'echo "gh budget=${{GH_BUDGET_WAIT_MAX_SECONDS:-unset}} $*" >> "{log}"\n'
                'if [ "$1 $2" = "api repos/o/r/git/ref/heads/nightly-next" ]; then echo ' + HEAD + "; exit 0; fi\n"
                "exit 1\n"
            )
            for f in bin_dir.iterdir():
                f.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "GITHUB_REPOSITORY": "o/r",
                   "SHA": OLD, "RUN_ID": "1", "RUN_ATTEMPT": "1", "RETRY": "0", "RETRY_BACKOFF_SECONDS": "0"}
            env.pop("GH_BUDGET_WAIT_MAX_SECONDS", None)
            start = time.monotonic()
            done = subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)
            return done, log.read_text() if log.exists() else "", time.monotonic() - start

    def test_the_head_is_read_with_ls_remote_and_no_api_call(self):
        done, calls, took = self.run_script(ls_remote_ok=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(f"nightly-next moved to {HEAD}", done.stdout)
        self.assertIn("ls-remote", calls)
        # The head is never read through the API; the only gh calls are the hand-off check's no-wait reads
        # (nightly_next_head_handoff.py), which never wait for a reset.
        self.assertNotIn("git/ref/heads", calls)
        for line in calls.splitlines():
            if line.startswith("gh "):
                self.assertTrue(line.startswith("gh budget=0 api "), line)
        self.assertLess(took, 20)

    def test_the_api_fallback_never_waits_for_a_reset(self):
        done, calls, _ = self.run_script(ls_remote_ok=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(f"nightly-next moved to {HEAD}", done.stdout)
        self.assertIn("gh budget=0 api repos/o/r/git/ref/heads/nightly-next", calls)

    def test_the_gh_calls_left_are_bounded(self):
        text = SCRIPT.read_text()
        self.assertIn('export GH_BUDGET_WAIT_MAX_SECONDS="${RETRY_GH_WAIT_SECONDS:-300}"', text)
        self.assertNotRegex(text, r'head=\$\(gh api')


if __name__ == "__main__":
    unittest.main()
