#!/usr/bin/env python3
"""gh_app_token.sh and gh_budget_wait.sh never call each other in a loop.

2026-12-15 05:48Z, a CI host: an elastic runner's memory group (cmux.slice/cmux-ci.slice) hit its limit and the kernel
killed 42 processes, all `gh`. Each of its OOM dumps listed about 53,000 `gh` processes of 8 MB each, all bash: the
wrappers, nested. The box's sshd hung until the box was hard-rebooted. A second `--install` in a job recorded the
wrapper installed before it as the real gh. gh_app_token's then pointed at gh_budget_wait's and gh_budget_wait's at
gh_app_token's, and each runs its REAL_GH as a child, so one `gh` call nested without end.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "scripts" / "ci" / "gh_app_token.sh"
BUDGET = ROOT / "scripts" / "ci" / "gh_budget_wait.sh"
REAL = "#!/bin/sh\necho call >> \"$FAKE_LOG\"\necho real-gh \"$@\"\n"


class WrapperLoop(unittest.TestCase):
    def setUp(self) -> None:
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = Path(t.name)
        (self.tmp / "real").mkdir()
        (self.tmp / "temp").mkdir()
        real = self.tmp / "real" / "gh"
        real.write_text(REAL)
        real.chmod(0o755)
        self.real = real
        self.ghpath = self.tmp / "github_path"
        self.ghpath.write_text("")
        self.log = self.tmp / "calls"

    def env(self) -> dict[str, str]:
        # A step's PATH: GITHUB_PATH's entries, the newest first, before the runner's own
        added = [p for p in self.ghpath.read_text().splitlines() if p][::-1]
        return {"PATH": ":".join(added + [str(self.tmp / "real"), "/usr/bin", "/bin"]), "HOME": str(self.tmp),
                "RUNNER_TEMP": str(self.tmp / "temp"), "GITHUB_PATH": str(self.ghpath), "RUNNER_TRACKING_ID": "job1",
                "GH_APP_TOKEN": "ghs_app", "GH_FALLBACK_TOKEN": "ghs_actions", "FAKE_LOG": str(self.log)}

    def install(self, script: Path) -> None:
        subprocess.run(["bash", str(script), "--install"], env=self.env(), check=True, capture_output=True, timeout=30)

    def chain(self) -> list[str]:
        """The gh a step runs, then each wrapper's REAL_GH, to the first that is no wrapper (at most 8 hops)."""
        first = next(Path(d) / "gh" for d in self.env()["PATH"].split(":") if (Path(d) / "gh").is_file())
        hops = [str(first)]
        for _ in range(8):
            m = re.search(r"^REAL_GH='([^']*)'", Path(hops[-1]).read_text(), re.M)
            if not m:
                break
            hops.append(m.group(1))
        return hops

    def test_a_second_install_of_each_keeps_one_chain_to_the_real_gh(self) -> None:
        for script in (APP, BUDGET, APP, BUDGET):
            self.install(script)
        hops = self.chain()
        self.assertEqual(len(hops), len(set(hops)), f"the wrappers loop: {hops}")
        self.assertEqual(hops[-1], str(self.real), hops)

    def test_a_second_install_refreshes_the_app_token(self) -> None:
        self.install(APP)
        env = self.env() | {"GH_APP_TOKEN": "ghs_app2"}
        subprocess.run(["bash", str(APP), "--install"], env=env, check=True, capture_output=True, timeout=30)
        self.assertEqual((self.tmp / "temp" / "gh-app-token" / "token").read_text(), "ghs_app2")

    def test_a_loop_past_the_depth_bound_stops_without_calling_gh(self) -> None:
        self.install(APP)
        self.install(BUDGET)
        env = self.env() | {"CMUX_GH_WRAPPER_DEPTH": "64", "GH_TOKEN": "ghs_actions"}
        run = subprocess.run(["gh", "api", "repos/o/r/contents/x"], env=env, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("gh wrapper loop", run.stderr)
        self.assertFalse(self.log.exists(), "the real gh was called")


if __name__ == "__main__":
    unittest.main()
