"""host.sh's checkout stops when git does not move the tree, and a pair's receipt names the commit that was built.

A pair (2026-12-14): `ios-live pair up SHA` exited 0 and wrote state.json with base SHA, but `git checkout` in the
pair's src had failed on a 0-byte .git/index.lock a dead git left 100 minutes before ("fatal: Unable to create ...
index.lock: File exists"). pair-up reads checkout in a command substitution, where bash drops `set -e`, so the
function went on, printed the sha asked for, and the build used the commit that was already there.

This runs host.sh's own checkout (with its helpers) on a throwaway clone, and the first lines of the pair-up arm as
host.sh has them, with fakes for the build steps only.
"""
from __future__ import annotations

import concurrent.futures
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
    return subprocess.run(["git", *args], cwd=cwd, env=ENV, check=True, capture_output=True, text=True,
                          timeout=60).stdout.strip()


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
_FUNCTIONS_PRELUDE = PRELUDE + "".join(function_source(f) for f in ("state_set", "index_lock_clear", "commit_here", "src_at",
                                                                 "checkout"))
_PAIR_UP_HEAD = pair_up_head()


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class CheckoutStopsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._base_tmp = Path(tempfile.mkdtemp(prefix="ios-live-base-")).resolve()
        cls.up = cls._base_tmp / "up"
        cls.up.mkdir()
        git(cls.up, "init", "-q", "-b", "main")
        (cls.up / "f").write_text("a\n")
        git(cls.up, "add", "f")
        git(cls.up, "commit", "-q", "-m", "a")
        cls.old = git(cls.up, "rev-parse", "HEAD")
        (cls.up / "f").write_text("b\n")
        git(cls.up, "commit", "-q", "-am", "b")
        cls.new = git(cls.up, "rev-parse", "HEAD")
        cls._tmpl_pair = cls._base_tmp / "pair"
        cls._tmpl_pair.mkdir()
        done = cls._bash_in(cls._tmpl_pair, f'checkout "{cls.old}"\n')
        assert (done.returncode, done.stdout.strip()) == (0, cls.old), done.stderr
        shutil.rmtree(cls._tmpl_pair / "src" / ".git" / "hooks", ignore_errors=True)

        scenarios = (
            "receipt_base",
            "failing_checkout",
            "git_checkout_failing",
            "stale_lock_no_git",
            "stale_lock_live_git",
            "lock_outside_src",
            "head_moved_during_build",
            "commit_missing",
        )
        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls._base_tmp, ignore_errors=True)

    @classmethod
    def _bash_in(cls, root: Path, body: str, **env: str) -> subprocess.CompletedProcess:
        script = _FUNCTIONS_PRELUDE + body
        return subprocess.run(
            ["bash", "-c", script],
            env=dict(ENV, T_ROOT=str(root), T_UP=cls.up.as_uri(), **env),
            capture_output=True,
            text=True,
            timeout=60,
        )

    @classmethod
    def _pair_up_in(cls, root: Path, ref: str, **env: str) -> subprocess.CompletedProcess:
        return cls._bash_in(root, FAKES + f'ref="{ref}"; patch=""\n' + _PAIR_UP_HEAD, **env)

    @staticmethod
    def _leave_lock(lock: Path, age_s: int) -> None:
        lock.write_bytes(b"")
        then = time.time() - age_s
        os.utime(lock, (then, then))

    @classmethod
    def _run_scenario(cls, name: str):
        case_tmp = Path(tempfile.mkdtemp(prefix=f"ios-live-{name}-")).resolve()
        try:
            root = case_tmp / "pair"
            shutil.copytree(cls._tmpl_pair, root, symlinks=True)
            src = root / "src"
            lock = src / ".git" / "index.lock"
            state = root / "state.json"
            built = root / "built"
            extra = {}

            if name == "receipt_base":
                done = cls._pair_up_in(root, cls.new)
            elif name == "failing_checkout":
                cls._leave_lock(lock, 5)
                done = cls._pair_up_in(root, cls.new)
            elif name == "git_checkout_failing":
                cls._leave_lock(lock, 5)
                script = "index_lock_clear() { :; }\n" + f'base="$(checkout "{cls.new}")"; echo "went on with $base"\n'
                done = cls._bash_in(root, script)
            elif name == "stale_lock_no_git":
                cls._leave_lock(lock, 6000)
                done = cls._pair_up_in(root, cls.new)
            elif name == "stale_lock_live_git":
                cls._leave_lock(lock, 6000)
                p = subprocess.Popen(["git", "60"], executable=shutil.which("sleep"), cwd=src)
                extra["live_pid"] = p.pid
                try:
                    done = cls._pair_up_in(root, cls.new)
                finally:
                    p.kill()
                    p.wait()
            elif name == "lock_outside_src":
                other = root / "test-src" / ".git"
                other.mkdir(parents=True)
                (other / "index.lock").write_bytes(b"")
                os.utime(other / "index.lock", (1, 1))
                cls._leave_lock(lock, 6000)
                done = cls._pair_up_in(root, cls.new)
                extra["other_lock_exists"] = (other / "index.lock").exists()
            elif name == "head_moved_during_build":
                done = cls._pair_up_in(root, cls.new, T_DURING_BUILD=f'git -C "$src" checkout -q --detach {cls.old}')
            elif name == "commit_missing":
                done = cls._pair_up_in(root, "1" * 40)
            else:
                raise AssertionError(f"unknown scenario: {name}")

            return name, {
                "done": done,
                "lock_path": str(lock),
                "lock_exists": lock.exists(),
                "state_exists": state.exists(),
                "state_text": state.read_text() if state.exists() else "",
                "built_exists": built.exists(),
                "built_text": built.read_text().strip() if built.exists() else "",
                "head": git(src, "rev-parse", "HEAD"),
                **extra,
            }
        finally:
            shutil.rmtree(case_tmp, ignore_errors=True)

    def test_pair_up_receipt_base_is_the_built_head(self) -> None:
        data = self._results["receipt_base"]
        done = data["done"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads(data["state_text"])["base"], self.new)
        self.assertEqual(data["built_text"], self.new)
        self.assertEqual(data["head"], self.new)

    def test_pair_up_with_a_failing_checkout_exits_nonzero_and_writes_no_receipt(self) -> None:
        # A young lock with nobody holding it is not the tool's to remove, so git's own checkout would fail on it.
        data = self._results["failing_checkout"]
        done = data["done"]
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn("nothing was checked out", done.stderr)
        self.assertFalse(data["state_exists"], "a receipt was written for a commit that was not checked out")
        self.assertFalse(data["built_exists"], "the build ran on the commit that was already there")
        self.assertEqual(data["head"], self.old)

    def test_git_checkout_failing_stops_checkout(self) -> None:
        # The incident's own failure, with the lock check out of the way: git refuses, checkout must not print a sha.
        data = self._results["git_checkout_failing"]
        done = data["done"]
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertNotIn("went on", done.stdout)
        self.assertIn("index.lock", done.stderr)
        self.assertIn(f"git checkout of {self.new[:12]}", done.stderr)
        self.assertEqual(data["head"], self.old)

    def test_stale_lock_with_no_git_is_removed_and_said(self) -> None:
        data = self._results["stale_lock_no_git"]
        done = data["done"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(f"removed the stale {data['lock_path']}", done.stderr)
        self.assertFalse(data["lock_exists"])
        self.assertEqual(json.loads(data["state_text"])["base"], self.new)
        self.assertEqual(data["head"], self.new)

    def test_stale_lock_with_a_live_git_in_src_is_kept(self) -> None:
        data = self._results["stale_lock_live_git"]
        done = data["done"]
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn(f"a git process (pid {data['live_pid']}) is working in", done.stderr)
        self.assertTrue(data["lock_exists"], "a lock a live git holds was removed")
        self.assertFalse(data["state_exists"])
        self.assertEqual(data["head"], self.old)

    def test_a_lock_outside_src_is_never_touched(self) -> None:
        data = self._results["lock_outside_src"]
        self.assertEqual(data["done"].returncode, 0)
        self.assertTrue(data["other_lock_exists"])

    def test_head_that_moved_during_the_build_writes_no_receipt(self) -> None:
        data = self._results["head_moved_during_build"]
        done = data["done"]
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn(f"is at {self.old}, not {self.new}", done.stderr)
        self.assertFalse(data["state_exists"])

    def test_a_commit_origin_lacks_fails_and_leaves_the_tree(self) -> None:
        data = self._results["commit_missing"]
        done = data["done"]
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertIn("no commit", done.stderr)
        self.assertFalse(data["state_exists"])
        self.assertEqual(data["head"], self.old)


class PartialCloneNeverLazyFetchesACommit(unittest.TestCase):
    """aws-m4pro-7 (2026-12): its ios-live src is a blobless clone of GitHub with no full mirror to borrow from, and
    `rev-parse -q --verify "$sha^{commit}"` of a commit it lacked made git fetch that commit from the promisor remote
    with no haves: every commit and tree behind it (about 869k objects), over 35 min on two `ios-live test --ref SHA`
    runs and a `pair up SHA`, once 10h46m. host.sh asks with commit_here (GIT_NO_LAZY_FETCH=1), and a miss is fetched
    by name, with this clone's commits as haves."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = Path(tempfile.mkdtemp(prefix="ios-live-partial-")).resolve()
        cls.up = cls.tmp / "up"
        cls.up.mkdir()
        git(cls.up, "init", "-q", "-b", "main")
        git(cls.up, "config", "uploadpack.allowFilter", "true")
        git(cls.up, "config", "uploadpack.allowAnySHA1InWant", "true")
        (cls.up / "f").write_text("a\n")
        git(cls.up, "add", "f")
        git(cls.up, "commit", "-q", "-m", "a")
        cls.old = git(cls.up, "rev-parse", "HEAD")

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def blobless_clone(self, name: str) -> Path:
        dest = self.tmp / name
        git(self.tmp, "clone", "-q", "--filter=blob:none", "--no-checkout", self.up.as_uri(), str(dest))
        self.assertEqual(git(dest, "config", "remote.origin.promisor"), "true")
        return dest

    def new_side_commit(self, name: str) -> str:
        """A commit the clone lacks, on a branch it never fetched (a fresh push of someone's head)."""
        git(self.up, "checkout", "-q", "-b", name, self.old)
        (self.up / "f").write_text(name + "\n")
        git(self.up, "commit", "-q", "-am", name)
        sha = git(self.up, "rev-parse", "HEAD")
        git(self.up, "checkout", "-q", "main")
        return sha

    @staticmethod
    def has_object(repo: Path, sha: str) -> bool:
        return subprocess.run(["git", "-C", str(repo), "cat-file", "-e", sha], env=dict(ENV, GIT_NO_LAZY_FETCH="1"),
                              capture_output=True, timeout=60).returncode == 0

    def bash(self, src: Path, body: str) -> subprocess.CompletedProcess:
        script = _FUNCTIONS_PRELUDE + body
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=60,
                              env=dict(ENV, T_ROOT=str(src.parent), T_UP=self.up.as_uri()))

    def test_a_plain_rev_parse_would_lazily_fetch_the_missing_commit(self) -> None:
        # The hazard itself, so the test below means something on this git.
        src = self.blobless_clone("plain")
        sha = self.new_side_commit("plain")
        subprocess.run(["git", "-C", str(src), "rev-parse", "-q", "--verify", sha + "^{commit}"], env=ENV,
                       capture_output=True, timeout=60)
        self.assertTrue(self.has_object(src, sha), "this git did not lazily fetch the commit (nothing to guard)")

    def test_commit_here_fails_on_a_missing_commit_and_fetches_nothing(self) -> None:
        src = self.blobless_clone("probe")
        sha = self.new_side_commit("probe")
        done = self.bash(src, f'src="$root/probe"; commit_here "$src" {sha} && echo found || echo missing\n')
        self.assertEqual(done.stdout.strip(), "missing", done.stderr)
        self.assertFalse(self.has_object(src, sha), "commit_here fetched the commit it was asked about")
        done = self.bash(src, f'src="$root/probe"; commit_here "$src" {self.old}\n')
        self.assertEqual((done.returncode, done.stdout.strip()), (0, self.old), done.stderr)

    def test_checkout_of_a_missing_commit_fetches_it_by_name(self) -> None:
        # The tree is named "src" as host.sh's is: checkout clones into it when it is not there.
        (self.tmp / "co").mkdir()
        src = self.tmp / "co" / "src"
        git(self.tmp, "clone", "-q", "--filter=blob:none", "--no-checkout", self.up.as_uri(), str(src))
        sha = self.new_side_commit("co")
        done = self.bash(src, f'checkout "{sha}"\n')
        self.assertEqual((done.returncode, done.stdout.strip()), (0, sha), done.stderr)
        self.assertEqual((src / "f").read_text(), "co\n")

    def test_every_commit_probe_in_host_sh_goes_through_commit_here(self) -> None:
        body = TEXT.replace(function_source("commit_here"), "")
        self.assertEqual(re.findall(r'git [^\n]*rev-parse[^\n]*\$(?:ref|want)\^\{commit\}', body), [])
        self.assertEqual(re.findall(r'git [^\n]*cat-file -e', body), [])


if __name__ == "__main__":
    unittest.main()
