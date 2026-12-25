#!/usr/bin/env python3
"""The git fixture helpers' GIT_CONFIG_GLOBAL file reads the person's global config the way plain git does.

Plain git reads $XDG_CONFIG_HOME/git/config (default ~/.config/git/config) first and ~/.gitconfig after it, so
~/.gitconfig wins a conflict, and it honors a custom XDG_CONFIG_HOME. At 40d04402 tests/git_fixture_env.py and
scripts/cmux-next/tests/lib/git-fixture.sh included ~/.gitconfig first and always ~/.config/git/config: with
conflicting commit.gpgsign they said true where plain git said false, and read the wrong XDG file.
This file makes no git repositories: it only reads config, and its reference environment is plain git on purpose.
Run: python3 -I tests/test_git_fixture_global_config.py
"""
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

PYTHON_PROBE = """
import importlib.util, subprocess, sys
spec = importlib.util.spec_from_file_location("git_fixture_env", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
for env, key in ((None, sys.argv[2]), (module.fixture_env(), sys.argv[2]), (None, sys.argv[3])):
    out = subprocess.run(["git", "config", "--get", key], env=env, capture_output=True, text=True)
    print(out.stdout.strip() or "<unset>")
"""


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class GlobalConfigMatchesPlainGit(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is GlobalConfigMatchesPlainGit:
            _ensure_fork_pool()

    """Python load, Python fixture_env and the shell helper each give plain git's value."""

    KEY = "commit.gpgsign"

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()

    def env(self, xdg: Path | None) -> dict:
        env = {key: value for key, value in os.environ.items()
               if not key.startswith("GIT_") and key not in ("XDG_CONFIG_HOME", "CMUX_GIT_FIXTURE_GLOBAL_DIR")}
        env.update(HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1", TMPDIR=str(self.root))
        if xdg is not None:
            env["XDG_CONFIG_HOME"] = str(xdg)
        return env

    def write(self, path: Path, value: str):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"[commit]\n\tgpgsign = {value}\n")

    def plain(self, env: dict) -> str:
        out = subprocess.run(["git", "config", "--get", self.KEY], cwd=self.root, env=env, capture_output=True,
                             text=True, stdin=subprocess.DEVNULL)
        return out.stdout.strip() or "<unset>"

    def helpers(self, env: dict) -> dict:
        python = subprocess.run([sys.executable, "-I", "-c", PYTHON_PROBE, str(ROOT / "tests" / "git_fixture_env.py"),
                                 self.KEY, "maintenance.auto"], cwd=self.root, env=env, capture_output=True, text=True,
                                check=True, stdin=subprocess.DEVNULL, timeout=60).stdout.split()
        shell = subprocess.run(["bash", "-c", 'source "$1" && { git config --get "$2" || echo "<unset>"; } '
                                '&& git config --get maintenance.auto', "_",
                                str(ROOT / "scripts/cmux-next/tests/lib/git-fixture.sh"), self.KEY],
                               cwd=self.root, env=env, capture_output=True, text=True, check=True,
                               stdin=subprocess.DEVNULL, timeout=60).stdout.split()
        return {"python load": python[0], "python fixture_env": python[1], "shell": shell[0],
                "python maintenance.auto": python[2], "shell maintenance.auto": shell[1]}

    def check(self, env: dict, case: str):
        expected = self.plain(env)
        seen = self.helpers(env)
        print(f"{case}: plain git {self.KEY}={expected}; helpers {seen}")
        for name in ("python load", "python fixture_env", "shell"):
            self.assertEqual(seen[name], expected, f"{case}: {name} {seen}")
        self.assertEqual(seen["python maintenance.auto"], "false", seen)
        self.assertEqual(seen["shell maintenance.auto"], "false", seen)
        return expected

    @_fork_case("GlobalConfigMatchesPlainGit")
    def test_default_xdg_and_home_gitconfig_conflict(self):
        self.write(self.home / ".config/git/config", "true")
        self.write(self.home / ".gitconfig", "false")
        self.assertEqual(self.check(self.env(None), "default XDG + ~/.gitconfig"), "false")

    @_fork_case("GlobalConfigMatchesPlainGit")
    def test_custom_xdg_and_home_gitconfig_conflict(self):
        xdg = self.root / "xdg"
        self.write(xdg / "git/config", "true")
        self.write(self.home / ".gitconfig", "false")
        # The default-location file must not be read when XDG_CONFIG_HOME points elsewhere.
        self.write(self.home / ".config/git/config", "yes-wrong-file")
        self.assertEqual(self.check(self.env(xdg), "custom XDG + ~/.gitconfig"), "false")

    @_fork_case("GlobalConfigMatchesPlainGit")
    def test_custom_xdg_path_with_quote_and_backslash(self):
        # The include path is a config-file string: a '"' or '\\' in it must be escaped, not end or bend it.
        xdg = self.root / 'x"y\\z #;'
        self.write(xdg / "git/config", "true")
        self.write(self.home / ".config/git/config", "yes-wrong-file")
        self.assertEqual(self.check(self.env(xdg), "custom XDG with quote and backslash"), "true")
        self.write(self.home / ".gitconfig", "false")
        self.assertEqual(self.check(self.env(xdg), "quoted XDG + ~/.gitconfig"), "false")

    @_fork_case("GlobalConfigMatchesPlainGit")
    def test_custom_xdg_alone(self):
        xdg = self.root / "xdg"
        self.write(xdg / "git/config", "true")
        self.write(self.home / ".config/git/config", "yes-wrong-file")
        self.assertEqual(self.check(self.env(xdg), "custom XDG only"), "true")

    @_fork_case("GlobalConfigMatchesPlainGit")
    def test_default_xdg_alone_and_neither(self):
        self.assertEqual(self.check(self.env(None), "no global config"), "<unset>")
        self.write(self.home / ".config/git/config", "true")
        self.assertEqual(self.check(self.env(None), "default XDG only"), "true")

    @_fork_case("GlobalConfigMatchesPlainGit")
    def test_global_config_includes_still_expand(self):
        # [include] path= keeps the person's own includes working.
        self.write(self.root / "included", "false")
        (self.home / ".gitconfig").write_text(f"[commit]\n\tgpgsign = true\n[include]\n\tpath = {self.root / 'included'}\n")
        self.assertEqual(self.check(self.env(None), "~/.gitconfig with its own include"), "false")



_FORK_CLASSES["GlobalConfigMatchesPlainGit"] = GlobalConfigMatchesPlainGit


if __name__ == "__main__":
    unittest.main()
