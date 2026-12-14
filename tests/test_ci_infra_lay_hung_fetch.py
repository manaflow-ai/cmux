"""ci-infra-lay fits its step's 2-minute limit when the fetch of ci-infra/stable hangs.

cmux run 49179234213 (ui shells build, feat-cmux-next 64ee25adb663) and the cmux-next head compile runs 49188028199,
49188816151 and 49189544047: the "Lay ci-stable scripts/ci" step printed nothing for 120 s and was cancelled, so
the job went red before it built anything. Callers give the step `timeout-minutes: 2`, but the lay's own retry budget was 3 x (50 s fetch + 50 s
checkout) plus sleeps, far over 2 minutes. Where HOME is the job's own /github/home, the per-sha cache died with
the job, so every lay there fetched from GitHub cold.

This test runs the action's real script with a git whose fetch never answers and asserts that the lay:
- stays inside its total budget,
- prints each attempt and names the cause,
- lays the newest warm cached copy when one exists, else keeps the checkout's copy with a warning,
- and that the default budget fits a 2-minute step with margin.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ACTION = Path(__file__).resolve().parents[1] / ".github/actions/ci-infra-lay/action.yml"
GIT = shutil.which("git")
NEW_SHA = "1" * 40
OLD_SHA = "2" * 40
BUDGET_S = 8


def lay_script() -> str:
    text = ACTION.read_text(encoding="utf-8")
    m = re.search(r"^      run: \|\n(.*)", text, re.S | re.M)
    assert m, "ci-infra-lay has no run block"
    return "\n".join(l[8:] for l in m.group(1).splitlines())


class LayHungFetch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        # ls-remote answers a ci-infra/stable no mirror or cache holds; fetch never answers.
        self.bin = base / "bin"
        self.bin.mkdir()
        fake = self.bin / "git"
        fake.write_text(
            "#!/bin/sh\n"
            'for a in "$@"; do\n'
            f'  [ "$a" = ls-remote ] && {{ printf "%s\\trefs/heads/ci-infra/stable\\n" {NEW_SHA}; exit 0; }}\n'
            '  [ "$a" = fetch ] && exec sleep 600\n'
            "done\n"
            f'exec "{GIT}" "$@"\n')
        fake.chmod(0o755)
        self.ws = base / "ws"
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.ws / "scripts/ci/build_result.py").write_text("# the checkout's stale copy\n")
        self.out = base / "out"
        self.out.write_text("")
        self.cache = base / "cache"
        self.cache.mkdir()

    def warm(self, sha: str, body: str) -> None:
        d = self.cache / sha
        (d / "scripts/ci").mkdir(parents=True)
        (d / "scripts/ci/build_result.py").write_text(body)
        (d / ".done").write_text("")

    def run_lay(self, budget: int | None = BUDGET_S) -> tuple[subprocess.CompletedProcess, float]:
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "LAY_PATH": "scripts/ci",
               "LAY_WHAT": "scripts", "LAY_PIN": "", "LAY_TOKEN": "", "GIT_TERMINAL_PROMPT": "0",
               "GIT_CONFIG_COUNT": "0", "GLAEDA_GIT_MIRROR_DIR": "/nonexistent",
               "CMUX_CI_INFRA_CACHE": str(self.cache), "GITHUB_WORKSPACE": str(self.ws),
               "GITHUB_OUTPUT": str(self.out)}
        if budget is not None:
            env["CMUX_CI_INFRA_LAY_BUDGET_S"] = str(budget)
        t0 = time.monotonic()
        # A lay that ignores its budget hangs here past the limit (the 2-minute step in miniature).
        r = subprocess.run(["bash", "-c", lay_script()], env=env, capture_output=True, text=True,
                           timeout=BUDGET_S * 3)
        return r, time.monotonic() - t0

    def test_hung_fetch_lays_the_warm_cached_copy_within_budget(self):
        self.warm(OLD_SHA, "# warm ci-stable copy\n")
        r, took = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(took, BUDGET_S + 4, f"the lay ran {took:.1f} s on a {BUDGET_S} s budget:\n{r.stdout}")
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# warm ci-stable copy\n",
                         f"the warm cached copy was not laid:\n{r.stdout}{r.stderr}")
        self.assertIn(f"ref={OLD_SHA}", self.out.read_text())
        self.assertRegex(r.stdout, r"fetch attempt 1")
        self.assertIn(OLD_SHA[:12], r.stdout)
        self.assertRegex(r.stdout, r"::warning::.*fetch of 1{12}")

    def test_hung_fetch_without_a_warm_copy_keeps_the_checkouts_copy_within_budget(self):
        r, took = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertLess(took, BUDGET_S + 4, f"the lay ran {took:.1f} s on a {BUDGET_S} s budget:\n{r.stdout}")
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# the checkout's stale copy\n")
        self.assertRegex(r.stdout, r"::warning::ci-infra lay: fetch of 1{12}")
        self.assertNotIn("ref=", self.out.read_text())

    def test_default_budget_fits_a_two_minute_step_with_margin(self):
        m = re.search(r"CMUX_CI_INFRA_LAY_BUDGET_S:-(\d+)", lay_script())
        self.assertIsNotNone(m, "the lay has no total budget (CMUX_CI_INFRA_LAY_BUDGET_S)")
        self.assertLessEqual(int(m.group(1)), 90, "the lay's budget leaves no margin under timeout-minutes: 2")

    def test_pool_worker_home_caches_outside_the_jobs_home(self):
        script = lay_script()
        self.assertIn("/github/home", script,
                      "where HOME is the job's own /github/home, a cache there is always cold")


if __name__ == "__main__":
    unittest.main()
