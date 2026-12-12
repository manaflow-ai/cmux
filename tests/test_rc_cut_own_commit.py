#!/usr/bin/env python3
"""An RC head is its own commit, never a feat-cmux-next tip (rc/v2.0.0 at e1a1da148af2, 2026-12-10).

scripts/release/cut-rc.sh cuts the RC as one empty commit of its own. An RC head that is still a
feat-cmux-next tip (its arm64-only commit manifest already published, write-once) no longer fails the
tree preflight: since #80541 the preflight reads the published tree with rc_tui_reuse.py, and the
publish step supplements the arm64-only manifest with a manifest-universal.json beside it
(detect-supplement), so the RC still ships universal macOS binaries.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
CUT = ROOT / "scripts/release/cut-rc.sh"


class RcCut(unittest.TestCase):
    def test_an_rc_head_on_the_feat_tip_still_publishes_universal(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("python3 scripts/cmux-next/rc_tui_reuse.py inspect", text)
        self.assertIn("rc_build_mode: ${{ steps.inspect.outputs.rc_build_mode }}", text)
        self.assertIn("python3 scripts/cmux-next/rc_tui_reuse.py detect-supplement", text)

    def test_cut_makes_one_empty_commit_of_its_own(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@e", "GIT_COMMITTER_NAME": "t",
                   "GIT_COMMITTER_EMAIL": "t@e", "GIT_CONFIG_GLOBAL": "/dev/null"}
            origin, work = Path(tmp, "origin.git"), Path(tmp, "work")
            run = lambda *a, cwd=tmp: subprocess.run(a, cwd=cwd, env=env, check=True, capture_output=True, text=True)
            run("git", "init", "-q", "--bare", str(origin))
            run("git", "init", "-q", "-b", "feat-cmux-next", str(work))
            Path(work, "f").write_text("x\n")
            run("git", "add", "f", cwd=work)
            run("git", "commit", "-q", "-m", "tip", cwd=work)
            run("git", "remote", "add", "origin", str(origin), cwd=work)
            run("git", "push", "-q", "origin", "feat-cmux-next", cwd=work)
            out = run("bash", str(CUT), "v9.9.9", cwd=work).stdout
            tip = run("git", "rev-parse", "feat-cmux-next", cwd=work).stdout.strip()
            rc = run("git", "--git-dir", str(origin), "rev-parse", "rc/v9.9.9").stdout.strip()
            self.assertNotEqual(rc, tip)
            self.assertEqual(run("git", "--git-dir", str(origin), "rev-parse", "rc/v9.9.9^").stdout.strip(), tip)
            self.assertEqual(run("git", "--git-dir", str(origin), "log", "-1", "--format=%s", rc).stdout.strip(),
                             "rc: cut v9.9.9")
            self.assertIn("rc/v9.9.9", out)

    def test_cut_refuses_a_bad_version(self) -> None:
        done = subprocess.run(["bash", str(CUT), "2.0.1"], capture_output=True, text=True)
        self.assertEqual(done.returncode, 2)


if __name__ == "__main__":
    unittest.main()
