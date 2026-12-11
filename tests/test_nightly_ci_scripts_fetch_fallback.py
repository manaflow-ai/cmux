#!/usr/bin/env python3
"""Detector: NIGHTLY's "Run cmux-infra's CI scripts" step (nightly.yml &ci-infra-scripts) survives a stalled git route.

Runs 48488239188 and 48494361771 (2026-12-10) failed when every git try stalled, once in the blobless checkout's lazy
promisor fetch ("curl 28 ... could not fetch <sha> from promisor remote"). The step bounds each git try, then takes
GitHub's codeload tarball; a ref GitHub says is missing fails at once with the ref and the credential named.
Run 48514857455's nightly-next-prebuild recovered this way ("trying codeload.github.com").
"""
from __future__ import annotations

import io
import os
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
SHA = "c" * 40


def step_script() -> str:
    doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
    for job in doc["jobs"].values():
        for step in job.get("steps", []) or []:
            if isinstance(step, dict) and str(step.get("name", "")).startswith("Run cmux-infra's CI scripts"):
                return step["run"]
    raise AssertionError("the &ci-infra-scripts step is gone from nightly.yml")


class CiScriptsFetchFallback(unittest.TestCase):
    def run_step(self, git_err: str, pin: str = "", only_ref_missing: str = "",
                 mirrors: str = "") -> tuple[int, str, Path]:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(tmp)])
        ws = tmp / "ws"
        (ws / "a/scripts/ci").mkdir(parents=True)
        (ws / "a/scripts/ci/tool.py").write_text("old\n")
        (tmp / "rt").mkdir()
        tarball = tmp / "stable.tgz"
        with tarfile.open(tarball, "w:gz") as tar:
            for name, data in (("cmux-stable/.cmux-infra-sha", SHA + "\n"), ("cmux-stable/scripts/ci/tool.py", "new\n")):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data.encode()))
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        log = tmp / "calls"
        real_git = subprocess.run(["bash", "-c", "command -v git"], capture_output=True, text=True).stdout.strip()
        (bin_dir / "git").write_text(
            "#!/bin/bash\n"
            'for a; do [ "$a" = ls-remote ] && exit 128; done\n'
            'for a; do if [ "$a" = fetch ]; then\n'
            f'  echo "git fetch ${{@: -1}}" >> "{log}"\n'
            # With only_ref_missing, that ref is missing and any other ref's fetch stalls (to codeload's tarball).
            + (f'  [ "${{@: -1}}" = "{only_ref_missing}" ] || {{ echo "fatal: stalled" >&2; exit 128; }}\n'
               if only_ref_missing else "")
            + f'  printf "%s\\n" "{git_err}" >&2; exit 128\n'
            f'fi; done\nexec {real_git} "$@"\n'
        )
        (bin_dir / "curl").write_text(
            "#!/bin/bash\n"
            f'echo "curl $*" >> "{log}"\n'
            'out=; while [ $# -gt 0 ]; do [ "$1" = -o ] && out=$2; shift; done\n'
            f'cp "{tarball}" "$out"; printf 200\n'
        )
        (bin_dir / "sleep").write_text("#!/bin/bash\nexit 0\n")
        for f in bin_dir.iterdir():
            f.chmod(0o755)
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "GITHUB_WORKSPACE": str(ws),
               "RUNNER_TEMP": str(tmp / "rt"), "RUNNER_TOOL_CACHE": str(tmp / "tool-cache"), "GITHUB_ENV": str(tmp / "env"), "GITHUB_STEP_SUMMARY": str(tmp / "sum"),
               "CI_INFRA_PIN": pin, "CI_INFRA_HOST_MIRROR": mirrors}
        done = subprocess.run(["bash", "-c", step_script()], env=env, capture_output=True, text=True, timeout=120)
        self._log = log.read_text() if log.exists() else ""
        return done.returncode, done.stdout + done.stderr, ws

    def test_a_stalled_promisor_fetch_falls_back_to_codeload(self):
        code, out, ws = self.run_step(
            "error: RPC failed; curl 28 Operation too slow. fatal: could not fetch " + SHA + " from promisor remote")
        self.assertEqual(code, 0, out)
        self.assertEqual(self._log.count("git fetch"), 2)
        self.assertIn("codeload.github.com/manaflow-ai/cmux/tar.gz/refs/heads/ci-infra/stable", self._log)
        self.assertEqual((ws / "a/scripts/ci/tool.py").read_text(), "new\n")
        self.assertIn("credential: none", out)

    def test_a_missing_ref_fails_at_once_naming_ref_and_credential(self):
        code, out, _ = self.run_step("fatal: couldn't find remote ref refs/heads/ci-infra/stable")
        self.assertEqual(self._log.count("git fetch"), 1)
        self.assertNotIn("curl", self._log)
        self.assertIn("refs/heads/ci-infra/stable", out)
        self.assertIn("is missing on GitHub", out)
        self.assertIn("credential: none", out)
        self.assertIn("::", out)
        del code  # #79177 made the overlay fail-soft: the exit is 0 or 1 depending on that; the message is the contract

    def test_a_missing_pin_takes_ci_stable_never_the_in_tree_copy(self):
        """A hand-set vars.CI_INFRA_PIN GitHub does not have (a cmux-infra sha, never published to cmux) took the
        in-tree scripts/ci, which lacks the nightly-steps decide calls: exit 127 (run 48612366996, 2026-12-10)."""
        pin = "a" * 40
        code, out, ws = self.run_step("fatal: remote error: upload-pack: not our ref " + pin, pin=pin, only_ref_missing=pin)
        self.assertEqual(code, 0, out)
        self.assertEqual(self._log.count("git fetch " + pin), 1)
        self.assertIn("git fetch refs/heads/ci-infra/stable", self._log)
        self.assertIn("codeload.github.com/manaflow-ai/cmux/tar.gz/refs/heads/ci-infra/stable", self._log)
        self.assertIn("taking ci-infra/stable instead", out)
        self.assertNotIn("this job runs its in-tree scripts/ci", out)
        self.assertEqual((ws / "a/scripts/ci/tool.py").read_text(), "new\n")

    def test_the_host_mirror_answers_with_no_github_request(self):
        """RC run 48747967228 attempt 2 (2026-12-11): the proxy and github.com both stalled and the step hit its
        3-minute bound. A host mirror holding ci-infra/stable serves it with no ls-remote, fetch or codeload."""
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(tmp)])
        up = tmp / "up"
        (up / "scripts/ci").mkdir(parents=True)
        (up / "scripts/ci/tool.py").write_text("mirror\n")
        (up / ".cmux-infra-sha").write_text(SHA + "\n")
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        for args in (["init", "-q", "-b", "ci-infra/stable"], ["add", "-A"], ["commit", "-q", "-m", "stable"]):
            subprocess.run(["git", *args], cwd=up, check=True, env=env, capture_output=True)
        mirror = tmp / "cmux.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(up), str(mirror)], check=True, capture_output=True)
        (mirror / "glaeda-verified").write_text("")
        (mirror / "FETCH_HEAD").write_text("")
        code, out, ws = self.run_step("fatal: stalled", mirrors=str(mirror))
        self.assertEqual(code, 0, out)
        self.assertNotIn("git fetch", self._log)
        self.assertNotIn("curl", self._log)
        self.assertEqual((ws / "a/scripts/ci/tool.py").read_text(), "mirror\n")

    def test_a_stale_mirror_is_not_asked(self):
        """A mirror whose passes fail (FETCH_HEAD over 20 minutes old) would serve an old ci-stable: GitHub answers."""
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(tmp)])
        mirror = tmp / "cmux.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "ci-infra/stable", str(mirror)], check=True,
                       capture_output=True)
        (mirror / "glaeda-verified").write_text("")
        (mirror / "FETCH_HEAD").write_text("")
        old = os.path.getmtime(mirror / "FETCH_HEAD") - 3600
        os.utime(mirror / "FETCH_HEAD", (old, old))
        code, out, ws = self.run_step("error: RPC failed; curl 28 Operation too slow.", mirrors=str(mirror))
        self.assertEqual(code, 0, out)
        self.assertEqual(self._log.count("git fetch"), 2)
        self.assertEqual((ws / "a/scripts/ci/tool.py").read_text(), "new\n")

    def test_a_mirror_without_the_ref_falls_through_to_github(self):
        """A mirror that predates glaeda's ci-infra/* refspec (or a Linux runner, with none) asks GitHub as before."""
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(tmp)])
        mirror = tmp / "cmux.git"
        subprocess.run(["git", "init", "-q", "--bare", str(mirror)], check=True, capture_output=True)
        (mirror / "glaeda-verified").write_text("")
        code, out, ws = self.run_step("error: RPC failed; curl 28 Operation too slow.", mirrors=str(mirror))
        self.assertEqual(code, 0, out)
        self.assertEqual(self._log.count("git fetch"), 2)
        self.assertEqual((ws / "a/scripts/ci/tool.py").read_text(), "new\n")


if __name__ == "__main__":
    unittest.main()
