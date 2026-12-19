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


# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)


def load(name):
    return _script_module.load(SOURCE / "scripts" / "ci" / f"{name}.py", name)


def dead_pid() -> int:
    child = subprocess.Popen([sys.executable, "-c", "pass"])
    child.wait()
    return child.pid


class SweepDeadHolders(unittest.TestCase):
    def check(self, module, prefix):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(tempfile, "tempdir", tmp):
            root = Path(tmp)
            gone, live, fresh, old, other = (root / (prefix + n) for n in ("dead", "live", "fresh", "old", "x"))
            for p in (gone, live, fresh, old):
                (p / "sub").mkdir(parents=True)
            (gone / ".owner-pid").write_text(str(dead_pid()))
            (live / ".owner-pid").write_text(str(os.getpid()))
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
            stale.mkdir()
            (stale / ".owner-pid").write_text(str(dead_pid()))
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
                (dead / ".owner-pid").write_text(str(dead_pid()))
                live = root / "ci-receipt-live"
                live.mkdir()
                (live / ".owner-pid").write_text(str(os.getpid()))
                self.assertEqual(scratch.sweep("ci-receipt-", repo), 1)
                self.assertFalse(dead.exists())
                self.assertTrue(live.exists())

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
