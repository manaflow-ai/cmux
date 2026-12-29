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
               "CMUX_CI_INFRA_LAY_MIRRORS": str(self.mirrors / "cmux.git"),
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



    def test_a_second_ls_remote_try_resolves_before_the_mirror(self):
        # ls-remote fails once, then answers the mirror's stable sha: the lay takes ls-remote's answer.
        sha = subprocess.check_output([GIT, "--git-dir", str(self.mirrors / "cmux.git"), "rev-parse",
                                       "refs/heads/ci-infra/stable"], text=True).strip()
        count = self.bin / "count"
        (self.bin / "git").write_text(
            '#!/bin/sh\nfor a in "$@"; do if [ "$a" = ls-remote ]; then\n'
            f'  if [ -f "{count}" ]; then printf "%s\\trefs/heads/ci-infra/stable\\n" {sha}; exit 0; fi\n'
            f'  touch "{count}"; exit 128; fi; done\nexec "{GIT}" "$@"\n')
        r = self.run_lay()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("trying again", r.stdout)
        self.assertNotIn("ls-remote did not answer", r.stdout)
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# ci-stable copy\n")

    def test_the_mirror_defaults_to_the_fleet_macs_path(self):
        # Without GLAEDA_GIT_MIRROR_DIR (sched-mac-asker jobs) the lay still reads the fleet Macs' mirror.
        self.assertIn('"${GLAEDA_GIT_MIRROR_DIR:-/Users/Shared/cmux-build-fleet/git}/cmux.git"', lay_script())
        self.assertNotIn("GLAEDA_GIT_MIRROR_DIR:-/nonexistent", lay_script())



    def test_silent_ls_remote_resolves_via_github_api_when_token_set(self):
        # When ls-remote fails and LAY_TOKEN is set, the lay resolves the commit SHA via curl
        # against the GitHub REST API before falling back to a mirror or stale checkout.
        expected = subprocess.check_output(
            [GIT, "--git-dir", str(self.mirrors / "cmux.git"), "rev-parse", "refs/heads/ci-infra/stable"],
            text=True,
        ).strip()
        fake_curl = self.bin / "curl"
        fake_curl.write_text(f"#!/bin/sh\nprintf '%s\\n' '{expected}'\n")
        fake_curl.chmod(0o755)
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "LAY_PATH": "scripts/ci",
               "LAY_WHAT": "scripts", "LAY_PIN": "", "LAY_TOKEN": "tok-test", "GIT_TERMINAL_PROMPT": "0",
               "GIT_CONFIG_COUNT": "0", "GLAEDA_GIT_MIRROR_DIR": str(self.mirrors),
               "CMUX_CI_INFRA_LAY_MIRRORS": str(self.mirrors / "cmux.git"),
               "CMUX_CI_INFRA_CACHE": str(self.cache), "GITHUB_WORKSPACE": str(self.ws),
               "GITHUB_OUTPUT": str(self.out)}
        r = subprocess.run([*ACTIONS_BASH, lay_script()], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("resolved ci-infra/stable", r.stdout)
        self.assertIn(f"ref={expected}", self.out.read_text())
        self.assertEqual((self.ws / "scripts/ci/build_result.py").read_text(), "# ci-stable copy\n")


class LayTestsReuseLocalGit(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.ws = base / "ws"
        (self.ws / "tests").mkdir(parents=True)
        (self.ws / "tests/test_keep.py").write_text("# staged version\n")
        (self.ws / "tests/test_replace.py").write_text("# old version\n")
        git("init", "-q", str(self.ws))
        git("add", "-A", cwd=self.ws)
        git("commit", "-q", "-m", "head", cwd=self.ws)
        self.head_sha = subprocess.check_output([GIT, "-C", str(self.ws), "rev-parse", "HEAD"], text=True).strip()

        self.stable_sha = "a" * 40
        self.cache = base / "cache"
        cdir = self.cache / self.stable_sha
        (cdir / "scripts/ci").mkdir(parents=True)
        (cdir / "tests").mkdir(parents=True)
        (cdir / "staged/tests").mkdir(parents=True)
        (cdir / "tests/test_keep.py").write_text("# ci-stable copy\n")
        (cdir / "tests/test_replace.py").write_text("# ci-stable copy\n")
        (cdir / "staged/tests/test_keep.py").write_text("# staged version\n")
        (cdir / ".cmux-infra-sha").write_text("b" * 40 + "\n")
        (cdir / ".done").write_text("")
        # Minimal staged_tests.py stub: unlinks tests/test_keep.py when git-dir holds GITHUB_SHA:tests/test_keep.py
        (cdir / "scripts/ci/staged_tests.py").write_text(
            "import subprocess, sys\n"
            "from pathlib import Path\n"
            "args = sys.argv[1:]\n"
            "root = Path(args[args.index('--root') + 1])\n"
            "sha = args[args.index('--git-sha') + 1]\n"
            "gdir = args[args.index('--git-dir') + 1]\n"
            "blob = subprocess.check_output(['git', '-C', gdir, 'cat-file', 'blob', f'{sha}:tests/test_keep.py'])\n"
            "if blob == (root / 'staged/tests/test_keep.py').read_bytes():\n"
            "    (root / 'tests/test_keep.py').unlink()\n"
        )

        # Fake git that fails loudly if fetch is ever attempted.
        self.bin = base / "bin"
        self.bin.mkdir()
        self.fetch_log = base / "fetch.log"
        fake = self.bin / "git"
        fake.write_text(
            "#!/bin/sh\n"
            f'for a in "$@"; do [ "$a" = fetch ] && {{ echo "$@" >> "{self.fetch_log}"; exit 99; }}; done\n'
            f'exec "{GIT}" "$@"\n'
        )
        fake.chmod(0o755)
        self.out = base / "out"
        self.out.write_text("")

    def run_lay(self, sha: str) -> subprocess.CompletedProcess:
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "LAY_PATH": "tests",
               "LAY_WHAT": "tests", "LAY_PIN": self.stable_sha, "LAY_TOKEN": "", "GIT_TERMINAL_PROMPT": "0",
               "GIT_CONFIG_COUNT": "0", "CMUX_CI_INFRA_CACHE": str(self.cache),
               "GITHUB_WORKSPACE": str(self.ws), "GITHUB_SHA": sha, "GITHUB_OUTPUT": str(self.out)}
        return subprocess.run([*ACTIONS_BASH, lay_script()], env=env, capture_output=True, text=True, timeout=60)

    def test_reuses_workspace_commit_without_network_fetch(self):
        r = self.run_lay(self.head_sha)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertFalse(self.fetch_log.exists(), "should reuse GITHUB_WORKSPACE without calling git fetch")
        self.assertEqual((self.ws / "tests/test_keep.py").read_text(), "# staged version\n")
        self.assertEqual((self.ws / "tests/test_replace.py").read_text(), "# ci-stable copy\n")

    def test_fetch_failure_warns_and_lays_all_copies_under_pipefail(self):
        r = self.run_lay("c" * 40)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertIn("staged_tests.py keep failed", r.stdout)
        self.assertEqual((self.ws / "tests/test_keep.py").read_text(), "# ci-stable copy\n")
        self.assertEqual((self.ws / "tests/test_replace.py").read_text(), "# ci-stable copy\n")


if __name__ == "__main__":
    unittest.main()
