"""ci-infra-lay lays the host mirror's ci-infra/stable when ls-remote does not answer.

cmux run 49137621415's aarch64 leg: the lay's ls-remote of ci-infra/stable got no answer in 20 s, so the job ran
the checkout's own stale scripts/ci. Its build_result.py refused the dSYM link, and the leg stored no result.
The host's git mirror holds ci-infra/stable, and the lay already reads that mirror for the tree.
This test runs the action's real script with a git whose ls-remote fails. A mirror holds ci-infra/stable, and
the test asserts the mirror's scripts/ci is laid.

It runs the script the way Actions runs `shell: bash` (`bash --noprofile --norc -eo pipefail`). Under plain
`bash -c` the no-mirror case passed here while the same path ended real steps with exit 1 and no message: the
fallback's `ls` of an empty cache, piped under pipefail (cmux run 49208178621, Real keychain import).
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ACTION = Path(__file__).resolve().parents[1] / ".github/actions/ci-infra-lay/action.yml"
GIT = shutil.which("git")
# What `shell: bash` runs a step with on GitHub Actions.
ACTIONS_BASH = ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c"]


def lay_script() -> str:
    text = ACTION.read_text(encoding="utf-8")
    m = re.search(r"^      run: \|\n(.*)", text, re.S | re.M)
    assert m, "ci-infra-lay has no run block"
    return "\n".join(l[8:] for l in m.group(1).splitlines())


def git(*args, cwd=None):
    subprocess.run([GIT, *args], cwd=cwd, check=True, capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                        "GIT_COMMITTER_EMAIL": "t@t"})


class LayMirrorFallback(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        src = base / "src"
        (src / "scripts/ci").mkdir(parents=True)
        (src / "scripts/ci/build_result.py").write_text("# ci-stable copy\n")
        (src / ".cmux-infra-sha").write_text("f" * 40 + "\n")
        git("init", "-q", "-b", "ci-infra/stable", str(src))
        git("add", "-A", cwd=src)
        git("commit", "-q", "-m", "stable", cwd=src)
        self.mirrors = base / "glaeda"
        git("clone", "-q", "--bare", str(src), str(self.mirrors / "cmux.git"))
        # A git whose ls-remote never answers; everything else is the real git.
        self.bin = base / "bin"
        self.bin.mkdir()
        fake = self.bin / "git"
        fake.write_text(f'#!/bin/sh\nfor a in "$@"; do [ "$a" = ls-remote ] && exit 128; done\nexec "{GIT}" "$@"\n')
        fake.chmod(0o755)
        self.ws = base / "ws"
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.ws / "scripts/ci/build_result.py").write_text("# the checkout's stale copy\n")
        self.out = base / "out"
        self.out.write_text("")
        self.cache = base / "cache"

    def run_lay(self) -> subprocess.CompletedProcess:
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "LAY_PATH": "scripts/ci",
               "LAY_WHAT": "scripts", "LAY_PIN": "", "LAY_TOKEN": "", "GIT_TERMINAL_PROMPT": "0",
               "GIT_CONFIG_COUNT": "0", "GLAEDA_GIT_MIRROR_DIR": str(self.mirrors),
               "CMUX_CI_INFRA_CACHE": str(self.cache), "GITHUB_WORKSPACE": str(self.ws),
               "GITHUB_OUTPUT": str(self.out)}
        return subprocess.run([*ACTIONS_BASH, lay_script()], env=env, capture_output=True, text=True, timeout=60)

    def test_a_silent_ls_remote_lays_the_mirrors_stable(self):
        r = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        laid = (self.ws / "scripts/ci/build_result.py").read_text()
        self.assertEqual(laid, "# ci-stable copy\n", f"the checkout's stale copy stayed:\n{r.stdout}{r.stderr}")
        self.assertRegex(self.out.read_text(), r"ref=[0-9a-f]{40}")

    def test_no_mirror_still_warns_and_keeps_the_checkouts_copy(self):
        shutil.rmtree(self.mirrors)
        r = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("did not resolve", r.stdout)
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# the checkout's stale copy\n")


if __name__ == "__main__":
    unittest.main()
