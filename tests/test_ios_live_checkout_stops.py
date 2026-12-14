"""host.sh's checkout stops when git does not move the tree, and a pair's receipt names the commit that was built.

A pair (2026-12-14): `ios-live pair up SHA` exited 0 and wrote state.json with base SHA, but `git checkout` in the
pair's src had failed on a 0-byte .git/index.lock a dead git left 100 minutes before ("fatal: Unable to create ...
index.lock: File exists"). pair-up reads checkout in a command substitution, where bash drops `set -e`, so the
function went on, printed the sha asked for, and the build used the commit that was already there.

This runs host.sh's own checkout (with its helpers) on a throwaway clone, and the first lines of the pair-up arm as
host.sh has them, with fakes for the build steps only.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST_SH = ROOT / "scripts" / "ios-live" / "host.sh"
TEXT = HOST_SH.read_text(encoding="utf-8")

ENV = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
           GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="protocol.file.allow",
           GIT_CONFIG_VALUE_0="always", GIT_TERMINAL_PROMPT="0")
ENV.pop("IOS_LIVE_INDEX_LOCK_STALE_S", None)


def function_source(name: str) -> str:
    m = re.search(rf"^{name}\(\) {{.*?^}}\n", TEXT, re.S | re.M)
    assert m, f"{name} not in host.sh"
    return m.group(0)


def pair_up_head() -> str:
    """The pair-up arm from its checkout to the state_set that writes the receipt, as host.sh has it."""
    m = re.search(r'^    t0=\$\(now_ms\); tag="\$\(pair_tag "\$pair"\)"\n.*?last_kind=pair-up [^\n]*\n', TEXT, re.S | re.M)
    assert m, "the pair-up arm's checkout-to-receipt lines are not in host.sh"
    return m.group(0)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=ENV, check=True, capture_output=True, text=True).stdout.strip()


PRELUDE = """set -euo pipefail
die() { echo "ios-live: $*" >&2; exit 1; }
root="$T_ROOT"; src="$root/src"; mirror="$root/no-mirror"; repo_url="$T_UP"; branch=main; pair=1
"""
FAKES = """now_ms() { echo 0; }
pair_tag() { echo livepair-test-$1; }
pick_xcode() { :; }; ensure_xcodegen() { :; }; keep_pair_runtimes() { :; }; build_ffi() { :; }; gen_project() { :; }
build_app() { echo "$(git -C "$src" rev-parse HEAD)" >"$root/built"; eval "${T_DURING_BUILD:-:}"; }
ensure_device() { :; }; ensure_axe_set() { :; }
udid=U; bundle_id=B; app=A; owner=o
"""


class CheckoutStopsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.up = self.tmp / "up"
        self.up.mkdir()
        git(self.up, "init", "-q", "-b", "main")
        (self.up / "f").write_text("a\n")
        git(self.up, "add", "f")
        git(self.up, "commit", "-q", "-m", "a")
        self.old = git(self.up, "rev-parse", "HEAD")
        (self.up / "f").write_text("b\n")
        git(self.up, "commit", "-q", "-am", "b")
        self.new = git(self.up, "rev-parse", "HEAD")
        self.root = self.tmp / "pair"
        self.root.mkdir()
        self.src = self.root / "src"
        self.lock = self.src / ".git" / "index.lock"
        self.state = self.root / "state.json"
        # The pair was built at the old commit before.
        done = self.checkout(self.old)
        self.assertEqual((done.returncode, done.stdout.strip()), (0, self.old), done.stderr)

    def bash(self, body: str, **env: str) -> subprocess.CompletedProcess:
        script = PRELUDE + "".join(function_source(f) for f in ("state_set", "index_lock_clear", "src_at", "checkout")) + body
        return subprocess.run(["bash", "-c", script], env=dict(ENV, T_ROOT=str(self.root), T_UP=self.up.as_uri(), **env),
                              capture_output=True, text=True)

    def checkout(self, ref: str, **env: str) -> subprocess.CompletedProcess:
        return self.bash(f'checkout "{ref}"\n', **env)

    def pair_up(self, ref: str, **env: str) -> subprocess.CompletedProcess:
        return self.bash(FAKES + f'ref="{ref}"; patch=""\n' + pair_up_head(), **env)

    def head(self) -> str:
        return git(self.src, "rev-parse", "HEAD")

    def leave_lock(self, age_s: int) -> None:
        self.lock.write_bytes(b"")
        then = time.time() - age_s
        os.utime(self.lock, (then, then))

    def git_named_process_in_src(self) -> subprocess.Popen:
        """A live process named git whose working directory is the pair's src (as a running `git checkout` there)."""
        p = subprocess.Popen(["git", "60"], executable=shutil.which("sleep"), cwd=self.src)
        self.addCleanup(p.wait)
        self.addCleanup(p.kill)
        return p

    def test_pair_up_receipt_base_is_the_built_head(self) -> None:
        done = self.pair_up(self.new)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads(self.state.read_text())["base"], self.new)
        self.assertEqual((self.root / "built").read_text().strip(), self.new)
        self.assertEqual(self.head(), self.new)

    def test_pair_up_with_a_failing_checkout_exits_nonzero_and_writes_no_receipt(self) -> None:
        # A young lock with nobody holding it is not the tool's to remove, so git's own checkout would fail on it.
        self.leave_lock(5)
        done = self.pair_up(self.new)
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn("nothing was checked out", done.stderr)
        self.assertFalse(self.state.exists(), "a receipt was written for a commit that was not checked out")
        self.assertFalse((self.root / "built").exists(), "the build ran on the commit that was already there")
        self.assertEqual(self.head(), self.old)

    def test_git_checkout_failing_stops_checkout(self) -> None:
        # The incident's own failure, with the lock check out of the way: git refuses, checkout must not print a sha.
        self.leave_lock(5)
        script = "index_lock_clear() { :; }\n" + f'base="$(checkout "{self.new}")"; echo "went on with $base"\n'
        done = self.bash(script)
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertNotIn("went on", done.stdout)
        self.assertIn("index.lock", done.stderr)
        self.assertIn(f"git checkout of {self.new[:12]}", done.stderr)
        self.assertEqual(self.head(), self.old)

    def test_stale_lock_with_no_git_is_removed_and_said(self) -> None:
        self.leave_lock(6000)
        done = self.pair_up(self.new)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(f"removed the stale {self.lock}", done.stderr)
        self.assertFalse(self.lock.exists())
        self.assertEqual(json.loads(self.state.read_text())["base"], self.new)
        self.assertEqual(self.head(), self.new)

    def test_stale_lock_with_a_live_git_in_src_is_kept(self) -> None:
        self.leave_lock(6000)
        p = self.git_named_process_in_src()
        done = self.pair_up(self.new)
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn(f"a git process (pid {p.pid}) is working in", done.stderr)
        self.assertTrue(self.lock.exists(), "a lock a live git holds was removed")
        self.assertFalse(self.state.exists())
        self.assertEqual(self.head(), self.old)

    def test_a_lock_outside_src_is_never_touched(self) -> None:
        other = self.root / "test-src" / ".git"
        other.mkdir(parents=True)
        (other / "index.lock").write_bytes(b"")
        os.utime(other / "index.lock", (1, 1))
        self.leave_lock(6000)
        self.assertEqual(self.pair_up(self.new).returncode, 0)
        self.assertTrue((other / "index.lock").exists())

    def test_head_that_moved_during_the_build_writes_no_receipt(self) -> None:
        done = self.pair_up(self.new, T_DURING_BUILD=f'git -C "$src" checkout -q --detach {self.old}')
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn(f"is at {self.old}, not {self.new}", done.stderr)
        self.assertFalse(self.state.exists())

    def test_a_commit_origin_lacks_fails_and_leaves_the_tree(self) -> None:
        done = self.pair_up("1" * 40)
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn("no commit", done.stderr)
        self.assertFalse(self.state.exists())
        self.assertEqual(self.head(), self.old)


if __name__ == "__main__":
    unittest.main()
