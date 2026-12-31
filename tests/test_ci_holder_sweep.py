"""fast-gates-base-*, fast-gate-webviews-base-* and ci-receipt-* temp folders of killed runs are swept by the next run (same class as
tests/test_web_lint_holder_reap.py)."""
import importlib.util
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SOURCE = Path(__file__).resolve().parents[1]


def load(name):
    if name in sys.modules:  # one module object per file, whichever loads it first (tests/test_script_module_loads.py)
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, SOURCE / "scripts" / "ci" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def dead_pid() -> int:
    child = subprocess.Popen([sys.executable, "-c", "pass"])
    child.wait()
    return child.pid


# A child that makes PATH its holder (CLAIM: the module's claim function, from FOLDER/MODULE.py), says so, and then
# exits (a killed run) or waits for stdin to close (a live one).
CLAIMER = (
    "import sys, pathlib\n"
    "sys.path.insert(0, sys.argv[1])\n"
    "module = __import__(sys.argv[2])\n"
    "getattr(module, sys.argv[3])(pathlib.Path(sys.argv[4]))\n"
    "print('claimed', flush=True)\n"
    "if sys.argv[5] == 'live': sys.stdin.read()\n")

CLAIMERS = {"ci_scratch": (SOURCE / "scripts" / "ci", "claim"),
            "web_lint_prepush": (SOURCE / "scripts", "claim_holder")}


def claimed(path: Path, live: bool, module: str = "ci_scratch", prefix=()) -> subprocess.Popen:
    folder, function = CLAIMERS[module]
    path.mkdir(parents=True, exist_ok=True)
    child = subprocess.Popen([*prefix, sys.executable, "-c", CLAIMER, str(folder), module, function, str(path),
                              "live" if live else "dead"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    if child.stdout.readline().strip() != "claimed":
        child.kill()
        raise RuntimeError("the claimer did not start")
    if not live:
        end(child)
    return child


def end(child: subprocess.Popen) -> None:
    child.stdin.close()
    child.wait(timeout=20)
    child.stdout.close()


def other_pid_namespace_prefix():
    """A command prefix that runs a process in a new PID namespace, or None where this host allows none."""
    for prefix in (["unshare", "--pid", "--fork", "--user", "--map-root-user"], ["unshare", "--pid", "--fork"]):
        try:
            probe = subprocess.run([*prefix, sys.executable, "-c",
                                    "import os; print(os.getpid(), os.readlink('/proc/self/ns/pid'))"],
                                   capture_output=True, text=True, timeout=20, check=False)
        except (OSError, subprocess.SubprocessError):
            continue
        if probe.returncode == 0 and probe.stdout.split()[1:] != [os.readlink("/proc/self/ns/pid")]:
            return prefix
    return None


class SweepDeadHolders(unittest.TestCase):
    def check(self, module, prefix):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(tempfile, "tempdir", tmp):
            root = Path(tmp)
            gone, live, fresh, old, other = (root / (prefix + n) for n in ("dead", "live", "fresh", "old", "x"))
            for p in (gone, live, fresh, old):
                (p / "sub").mkdir(parents=True)
            claimed(gone, live=False)
            owner = claimed(live, live=True)
            self.addCleanup(end, owner)
            past = time.time() - 3600
            os.utime(old, (past, past))
            keep = root / "unrelated"
            keep.mkdir()
            self.assertEqual(module.sweep_dead_holders(prefix), 2)
            self.assertFalse(gone.exists())
            self.assertFalse(old.exists())
            self.assertTrue(live.exists())
            self.assertTrue(fresh.exists())
            self.assertTrue(keep.exists())

    def test_fast_gates(self):
        self.check(load("cmux_next_fast_gates"), "fast-gates-base-")

    def test_ci_receipt(self):
        self.check(load("ci_receipt"), "ci-receipt-")

    def test_webviews_base(self):
        self.check(load("fast_gate_webviews_checks"), "fast-gate-webviews-base-")

    def test_webviews_base_holder_names_its_owner(self):
        module = load("fast_gate_webviews_checks")
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(tempfile, "tempdir", tmp):
            repo = Path(tmp) / "repo"
            (repo / "webviews").mkdir(parents=True)
            git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            (repo / "webviews" / "package.json").write_text("{}")
            subprocess.run(git + ["add", "-A"], check=True)
            subprocess.run(git + ["commit", "-qm", "base"], check=True)
            stale = Path(tmp) / (module.HOLDER_PREFIX + "killed")
            claimed(stale, live=False)
            tree = module.BaseTree(repo, "HEAD")
            with mock.patch.object(module, "shares_deps", return_value=True), \
                    mock.patch.object(module, "generate_strings"):
                (repo / "webviews" / "node_modules").mkdir()
                webviews = tree.webviews()
            self.assertIsNotNone(webviews)
            self.assertFalse(stale.exists(), "a killed run's holder is swept by the next base checkout")
            self.assertEqual((webviews.parent.parent / ".owner-pid").read_text(), str(os.getpid()))
            tree.close()
            self.assertFalse(webviews.parent.parent.exists())


class CiScratch(unittest.TestCase):
    def repo(self, tmp):
        repo = Path(tmp) / "repo"
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        return repo

    def test_scratch_is_in_the_git_common_dir_not_tmpdir(self):
        scratch = load("ci_scratch")
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, clear=False):
            os.environ.pop("CMUX_CI_SCRATCH", None)
            os.environ.pop("GITHUB_ACTIONS", None)
            repo = self.repo(tmp)
            root = scratch.scratch_root(repo)
            self.assertEqual(root, (repo / ".git" / scratch.SCRATCH_DIRNAME).resolve())
            holder = scratch.make_holder("ci-receipt-", repo)
            self.assertEqual(holder.parent, root)
            self.assertEqual((holder / ".owner-pid").read_text(), str(os.getpid()))

    def test_env_names_the_scratch_and_actions_keeps_tmpdir(self):
        scratch = load("ci_scratch")
        with tempfile.TemporaryDirectory() as tmp:
            with mock.patch.dict(os.environ, {"CMUX_CI_SCRATCH": str(Path(tmp) / "named")}):
                self.assertEqual(scratch.scratch_root(), Path(tmp) / "named")
            env = {"GITHUB_ACTIONS": "true"}
            with mock.patch.dict(os.environ, env), mock.patch.object(tempfile, "tempdir", tmp):
                os.environ.pop("CMUX_CI_SCRATCH", None)
                self.assertEqual(scratch.scratch_root(), Path(tmp))

    def test_sweep_reaches_another_sessions_dead_holder_in_the_shared_scratch(self):
        scratch = load("ci_scratch")
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as other_tmp, \
                mock.patch.object(tempfile, "tempdir", other_tmp):
            repo = self.repo(tmp)
            with mock.patch.dict(os.environ, clear=False):
                os.environ.pop("CMUX_CI_SCRATCH", None)
                os.environ.pop("GITHUB_ACTIONS", None)
                root = scratch.scratch_root(repo)
                dead = root / "ci-receipt-dead"
                (dead / "merge").mkdir(parents=True)
                claimed(dead, live=False)
                live = root / "ci-receipt-live"
                scratch.claim(live.mkdir() or live)
                self.assertEqual(scratch.sweep("ci-receipt-", repo), 1)
                self.assertFalse(dead.exists())
                self.assertTrue(live.exists())

    def test_make_holder_holds_its_lock_until_the_owner_exits(self):
        scratch = load("ci_scratch")
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"CMUX_CI_SCRATCH": tmp}):
            holder = scratch.make_holder("ci-receipt-")
            self.assertTrue((holder / scratch.OWNER_LOCK).exists())
            self.assertEqual((holder / scratch.OWNER_NS).read_text(), scratch.namespace_id())
            self.assertEqual(sorted(p.name for p in holder.iterdir()),
                             sorted([scratch.OWNER_LOCK, scratch.OWNER_NS, scratch.OWNER_PID]))
            self.assertFalse(scratch.owner_gone(holder), "this process holds it")
            self.assertEqual(scratch.sweep("ci-receipt-"), 0)
            self.assertTrue(holder.exists())

    def sweep_both(self, setup):
        """Run SETUP(root, module_name) -> {holder: should_stay} and sweep with ci_scratch.sweep and with
        web_lint_prepush's sweep_orphan_holders (its own copy of the rules)."""
        scratch = load("ci_scratch")
        spec = importlib.util.spec_from_file_location("web_lint_prepush_sweep", SOURCE / "scripts" / "web_lint_prepush.py")
        lint = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = lint
        spec.loader.exec_module(lint)
        for name, prefix, run in (("ci_scratch", "ci-receipt-", lambda root: scratch.sweep("ci-receipt-", root)),
                                  ("web_lint_prepush", lint.HOLDER_PREFIX,
                                   lambda root: lint.sweep_orphan_holders(root))):
            with self.subTest(module=name), tempfile.TemporaryDirectory() as tmp, \
                    mock.patch.object(tempfile, "tempdir", tmp), mock.patch.dict(os.environ, {"CMUX_CI_SCRATCH": tmp}):
                expect = setup(Path(tmp), name, prefix)
                run(Path(tmp))
                for holder, stays in expect.items():
                    self.assertEqual(holder.exists(), stays, f"{holder.name} should {'stay' if stays else 'go'}")

    def test_live_owner_in_another_pid_namespace_is_kept(self):
        # Claude Code's sandboxed Bash runs each command in its own PID namespace: the owner's pid (2 inside its
        # namespace) is no process here, so os.kill said ProcessLookupError and the old sweep deleted a live run's
        # worktree mid-gate. Its lock is still held: it stays.
        def setup(root, module, prefix):
            live = root / (prefix + "other-ns")
            (live / "merge" / "scripts").mkdir(parents=True)
            owner = claimed(live, live=True, module=module)
            self.addCleanup(end, owner)
            (live / ".owner-pid").write_text(str(dead_pid()))  # what its namespace says its pid is
            (live / ".owner-ns").write_text("pid:[1] " + load("ci_scratch").namespace_id().split(" ")[-1])
            gone = root / (prefix + "killed")
            claimed(gone, live=False, module=module)
            return {live: True, gone: False}
        self.sweep_both(setup)

    def test_live_owner_in_a_real_other_pid_namespace_is_kept(self):
        prefix = other_pid_namespace_prefix()
        if prefix is None:
            self.skipTest("this host makes no PID namespace (unshare)")

        def setup(root, module, holder_prefix):
            live = root / (holder_prefix + "other-ns")
            owner = claimed(live, live=True, module=module, prefix=prefix)
            self.addCleanup(end, owner)
            self.assertNotEqual((live / ".owner-ns").read_text(), load("ci_scratch").namespace_id())
            gone = root / (holder_prefix + "killed")
            claimed(gone, live=False, module=module, prefix=prefix)
            return {live: True, gone: False}
        self.sweep_both(setup)

    def test_holders_of_older_versions(self):
        # Only .owner-pid: the pid is believed only where .owner-ns says it means something; else age decides.
        def setup(root, module, prefix):
            scratch = load("ci_scratch")
            mine = scratch.namespace_id()
            made = {}
            for name, pid, ns, age, stays in (
                    ("legacy-fresh-dead-pid", dead_pid(), None, 0, True),  # maybe another namespace's live run
                    ("legacy-stale-dead-pid", dead_pid(), None, 3 * 3600, False),
                    ("legacy-live-pid", os.getpid(), None, 0, True),
                    ("same-ns-dead-pid", dead_pid(), mine, 0, False),
                    ("same-ns-live-pid", os.getpid(), mine, 0, True),
                    ("other-ns-fresh", dead_pid(), "pid:[1] " + mine.split(" ")[-1], 0, True),
                    ("other-boot", os.getpid(), mine.split(" ")[0] + " another-boot", 0, False)):
                holder = root / (prefix + name)
                holder.mkdir()
                (holder / ".owner-pid").write_text(str(pid))
                if ns is not None:
                    (holder / ".owner-ns").write_text(ns)
                if age:
                    past = time.time() - age
                    os.utime(holder, (past, past))
                made[holder] = stays
            return made
        self.sweep_both(setup)

    def test_sigterm_runs_the_finally_blocks(self):
        self.assert_signal_runs_finally(signal.SIGTERM)

    def test_sighup_runs_the_finally_blocks(self):
        # A closed session sends SIGHUP; Python's default died with the holder left behind.
        self.assert_signal_runs_finally(signal.SIGHUP)

    def assert_signal_runs_finally(self, number):
        code = (
            "import sys, os, time, signal\n"
            "sys.path.insert(0, sys.argv[1])\n"
            "import ci_scratch\n"
            "ci_scratch.term_runs_cleanup()\n"
            "try:\n"
            "    print('ready', flush=True); time.sleep(30)\n"
            "finally:\n"
            "    open(sys.argv[2], 'w').write('cleaned')\n")
        with tempfile.TemporaryDirectory() as tmp:
            mark = Path(tmp) / "mark"
            child = subprocess.Popen([sys.executable, "-c", code, str(SOURCE / "scripts" / "ci"), str(mark)],
                                     stdout=subprocess.PIPE, text=True)
            child.stdout.readline()
            child.send_signal(number)
            child.wait(timeout=20)
            self.assertEqual(mark.read_text(), "cleaned")
            self.assertEqual(child.returncode, 128 + number)


if __name__ == "__main__":
    unittest.main()
