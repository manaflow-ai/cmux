#!/usr/bin/env python3
"""clone-keeps-promisor.sh: a local clone of a blobless step checkout can still check out.

cmux#64610's ui-proof look (2026-11-30) died in swap-binary.sh. Its warm src was a
`git clone` of the step checkout, which is blob:none and whose promisor bundle the step had removed. The clone had
the commits but neither the blobs nor a promisor, so its checkout failed with "unable to read sha1 file of PATH".

And it is a no-op, never an exit, for a checkout that is no partial clone. On 2026-12-02 a nightly runner's checkout
came from github.com (a plain shallow fetch) when the fleet git mirror lacked the commit. The promisor lookup's
`git config --get-regexp` found nothing and exited 1, and under the callers' `set -euo pipefail` swap-binary.sh ended
with no message: nightly.yml's build-live-code-variant failed for fbee8f92 and 2a0d743a.
    python3 scripts/cmux-next/tests/test_clone_keeps_promisor.py
"""

import importlib.util
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
LIB = ROOT / "scripts/cmux-next/lib/clone-keeps-promisor.sh"
SWAP_BINARY = ROOT / "scripts/cmux-next/swap-binary.sh"
# The shell options every caller sources the library under (swap-binary.sh, scripts/measure/*.sh).
CALLER_OPTIONS = "set -euo pipefail"

_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(git_fixture_env)


class CloneKeepsPromisorTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="clone-promisor-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.env = git_fixture_env.without_auto_maintenance({**os.environ, "HOME": str(self.tmp / "home")})
        self.env.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                         "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_NOSYSTEM": "1"})
        self.upstream = self.tmp / "upstream"
        self.git("init", "-q", "-b", "main", str(self.upstream))
        for k in ("uploadpack.allowFilter", "uploadpack.allowAnySHA1InWant"):
            self.git("-C", str(self.upstream), "config", k, "true")
        (self.upstream / "design").mkdir()
        for i in range(3):
            (self.upstream / f"design/shot{i}.png").write_text(f"pixels {i}\n")
        self.git("-C", str(self.upstream), "add", "-A")
        self.git("-C", str(self.upstream), "commit", "-qm", "base")
        (self.upstream / "head.txt").write_text("head\n")
        self.git("-C", str(self.upstream), "add", "-A")
        self.git("-C", str(self.upstream), "commit", "-qm", "head")
        self.url = f"file://{self.upstream}"
        # The step checkout: blob:none, only the files it read, and its promisor a bundle that is gone.
        self.step = self.tmp / "step"
        self.git("clone", "-q", "--filter=blob:none", "--no-checkout", self.url, str(self.step))
        self.git("-C", str(self.step), "checkout", "-q", "HEAD", "--", "head.txt")
        self.git("-C", str(self.step), "remote", "set-url", "origin", str(self.tmp / "gone.bundle"))

    def git(self, *args, check=True):
        r = subprocess.run(["git", *args], env=self.env, text=True, capture_output=True)
        if check:
            self.assertEqual(r.returncode, 0, f"git {args}: {r.stderr}")
        return r

    def keep(self, frm, to):
        script = f'{CALLER_OPTIONS}; source "{LIB}"; clone_keeps_promisor "$1" "$2"; echo kept'
        r = subprocess.run(["bash", "-c", script, "_", str(frm), str(to)],
                           env={**self.env, "CMUX_PROMISOR_URL": self.url}, text=True, capture_output=True)
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "kept"), r.stderr)

    def test_a_plain_clone_of_the_step_checkout_checks_out(self):
        control = self.tmp / "control"
        self.git("clone", "-q", "--no-checkout", str(self.step), str(control))
        r = self.git("-C", str(control), "checkout", "-q", "--force", "--detach", "HEAD", check=False)
        self.assertIn("unable to read sha1 file", r.stderr, "the fixture no longer reproduces the cmux#64610 look failure")

        src = self.tmp / "src"
        self.git("clone", "-q", "--no-checkout", str(self.step), str(src))
        self.keep(self.step, src)
        self.git("-C", str(src), "checkout", "-q", "--force", "--detach", "HEAD")
        self.assertEqual((src / "design/shot2.png").read_text(), "pixels 2\n")

    def test_a_warm_clone_made_before_the_fix_is_healed(self):
        src = self.tmp / "src"
        self.git("clone", "-q", "--no-checkout", str(self.step), str(src))
        self.git("-C", str(src), "checkout", "-q", "--force", "--detach", "HEAD", check=False)  # fails, as the warm src did
        self.keep(self.step, src)
        self.git("-C", str(src), "checkout", "-q", "--force", "--detach", "HEAD")
        self.assertEqual((src / "design/shot0.png").read_text(), "pixels 0\n")

    def test_a_bare_shared_mirror_adds_a_worktree(self):
        mirror = self.tmp / "mirror.git"
        git_fixture_env.clone_repo(self.step, mirror, "--bare", "--shared", env=self.env)
        self.keep(self.step, mirror)
        self.git("-C", str(mirror), "worktree", "add", "-q", "--detach", str(self.tmp / "arm"), "HEAD")
        self.assertEqual((self.tmp / "arm/design/shot1.png").read_text(), "pixels 1\n")

    def test_a_real_promisor_url_is_kept_and_a_full_clone_is_left_alone(self):
        step2 = self.tmp / "step2"
        self.git("clone", "-q", "--filter=blob:none", "--no-checkout", self.url, str(step2))
        src = self.tmp / "src2"
        self.git("clone", "-q", "--no-checkout", str(step2), str(src))
        r = subprocess.run(["bash", "-c", f'{CALLER_OPTIONS}; source "{LIB}"; clone_keeps_promisor "$1" "$2"', "_",
                            str(step2), str(src)],
                           env={**self.env, "CMUX_PROMISOR_URL": "https://example.invalid/x.git"}, text=True,
                           capture_output=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.git("-C", str(src), "config", "remote.cmux-promisor.url").stdout.strip(), self.url)
        full = self.tmp / "full"
        self.git("clone", "-q", self.url, str(full))
        dest = self.tmp / "dest"
        self.git("clone", "-q", "--no-checkout", str(full), str(dest))
        self.keep(full, dest)
        self.assertNotEqual(self.git("-C", str(dest), "config", "extensions.partialclone", check=False).returncode, 0)

    def test_swap_binary_builds_from_a_checkout_that_is_no_partial_clone(self):
        # The checkout a nightly runner gets from github.com when the fleet mirror lacks the commit: actions/checkout's
        # init, then a plain depth-1 fetch of the sha (no filter), then a detached checkout.
        head = self.git("-C", str(self.upstream), "rev-parse", "HEAD").stdout.strip()
        step = self.tmp / "github-step"
        self.git("init", "-q", str(step))
        self.git("-C", str(step), "remote", "add", "origin", self.url)
        self.git("-C", str(step), "fetch", "-q", "--no-tags", "--depth=1", "origin",
                 f"+{head}:refs/remotes/origin/nightly-next")
        self.git("-C", str(step), "checkout", "-q", "--detach", head)
        self.assertNotEqual(self.git("-C", str(step), "config", "extensions.partialclone", check=False).returncode, 0)
        # swap-binary.sh build's own source step (prepare_src), under the script's own shell options, into a cold src.
        src = self.tmp / "root/src"
        r = subprocess.run(["bash", str(SWAP_BINARY), "prepare-src", str(src), str(step), head], text=True,
                           capture_output=True, env={**self.env, "CMUX_SWAP_BINARY_FETCH_URL": self.url,
                                                     "CMUX_PROMISOR_URL": self.url})
        self.assertEqual(r.returncode, 0, f"swap-binary.sh prepare-src ended {r.returncode} (stderr: {r.stderr!r})")
        self.assertEqual(self.git("-C", str(src), "rev-parse", "HEAD").stdout.strip(), head)
        self.assertEqual((src / "design/shot1.png").read_text(), "pixels 1\n")
        # A full checkout needs no promisor, so none is added.
        self.assertNotEqual(self.git("-C", str(src), "config", "extensions.partialclone", check=False).returncode, 0)

    def test_every_local_clone_of_the_checkout_keeps_its_promisor(self):
        # The class: any script that `git clone`s its own checkout ("$repo") must call clone_keeps_promisor after it.
        clone = re.compile(r'git (-C \S+ )?clone [^|;]*"\$repo"')
        offenders = []
        for path in sorted((ROOT / "scripts").rglob("*.sh")):
            if "tests" in path.parts:  # a test's own fixture clone, not a step checkout
                continue
            text = path.read_text(errors="replace")
            if clone.search(text) and "clone_keeps_promisor" not in text:
                offenders.append(str(path.relative_to(ROOT)))
        self.assertEqual(offenders, [], "a local clone of a blobless step checkout needs clone_keeps_promisor")


if __name__ == "__main__":
    unittest.main()
