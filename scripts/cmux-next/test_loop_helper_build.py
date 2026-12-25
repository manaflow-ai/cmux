#!/usr/bin/env python3
"""loop.py build_env: a change to the Screen Sharing helper's own crates lets the slot's build compile that helper
(CMUX_NEXT_SCREEN_HELPER_BUILD), so the leased DEV app runs the change's Computer Use engine and not the installed
NIGHTLY's helper (cmux#83668, 2026-12-14); any other change leaves the variable unset.
Run: python3 scripts/cmux-next/test_loop_helper_build.py
"""
import importlib.util
import multiprocessing
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

SCRIPT = (HERE / "build-screen-sharing-helper.sh").read_text(encoding="utf-8")


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args], check=True,
                   capture_output=True)


_FORK_CLASSES = {}
_FORK_METHODS = {}
_FORK_RESULTS = {}
_FORK_STARTED = set()


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.setdefault(cls_name, []).append((cls_name, fn.__name__))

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


def _ensure_fork_pool(cls_name):
    methods = _FORK_METHODS.get(cls_name)
    if cls_name in _FORK_STARTED or not methods or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(methods), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED.add(cls_name)
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, methods)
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


class HelperSourceChanged(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._template_tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls._template_tmp.cleanup)
        repo = Path(cls._template_tmp.name) / "repo"
        repo.mkdir()
        git(repo, "init", "-q")
        hooks = repo / ".git" / "hooks"
        if hooks.is_dir():
            shutil.rmtree(hooks)
        (repo / "scripts/cmux-next").mkdir(parents=True)
        (repo / loop.HELPER_SCRIPT).write_text(SCRIPT, encoding="utf-8")
        (repo / "cmux-tui/crates/cmux-computer-use").mkdir(parents=True)
        (repo / "cmux-tui/crates/cmux-computer-use/lib.rs").write_text("a\n")
        (repo / "other.txt").write_text("a\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "base")
        git(repo, "update-ref", f"refs/remotes/origin/{loop.BASE_BRANCH}", "HEAD")
        cls._template_repo = repo
        if cls is HelperSourceChanged:
            _ensure_fork_pool("HelperSourceChanged")

    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name) / "repo"
        shutil.copytree(self._template_repo, self.repo)
        self.p = {"checkout": self.repo}

    def commit(self, path):
        (self.repo / path).write_text("b\n")
        git(self.repo, "commit", "-qam", "change")

    @_fork_case("HelperSourceChanged")
    def test_the_helper_inputs_are_read_from_the_script(self):
        paths = loop.helper_inputs(SCRIPT)
        self.assertIn("cmux-tui/crates/cmux-computer-use", paths)
        self.assertIn("scripts/ci/screen_sharing_helper_release.py", paths)

    @_fork_case("HelperSourceChanged")
    def test_no_change_reads_false(self):
        self.assertFalse(loop.helper_source_changed(self.p))

    @_fork_case("HelperSourceChanged")
    def test_an_unrelated_change_reads_false(self):
        self.commit("other.txt")
        self.assertFalse(loop.helper_source_changed(self.p))

    @_fork_case("HelperSourceChanged")
    def test_a_computer_use_crate_change_reads_true(self):
        self.commit("cmux-tui/crates/cmux-computer-use/lib.rs")
        self.assertTrue(loop.helper_source_changed(self.p))

    @_fork_case("HelperSourceChanged")
    def test_a_missing_checkout_reads_false(self):
        self.assertFalse(loop.helper_source_changed({"checkout": self.repo / "nope"}))


class BuildAllowed(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is BuildAllowed:
            _ensure_fork_pool("BuildAllowed")

    def allowed(self, **env):
        base = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS", "NX_JOB_ID",
                                                                 "CMUX_FLEET_BUILD_TAG", "CMUX_NEXT_SCREEN_HELPER_BUILD")}
        with tempfile.TemporaryDirectory() as d:
            base.update(env, CMUX_NO_LOCAL_BUILDS_FILE=str(Path(d) / "absent"))
            return subprocess.run([str(HERE / "build-screen-sharing-helper.sh"), "--check-build-allowed"], env=base,
                                  stdin=subprocess.DEVNULL, timeout=60).returncode == 0

    @_fork_case("BuildAllowed")
    def test_only_the_slot_variable_or_a_fleet_tag_allows_a_build(self):
        self.assertFalse(self.allowed())
        self.assertTrue(self.allowed(CMUX_NEXT_SCREEN_HELPER_BUILD="1"))
        self.assertTrue(self.allowed(CMUX_FLEET_BUILD_TAG="t"))

    @_fork_case("BuildAllowed")
    def test_a_marked_interactive_mac_still_builds_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            marker = Path(d) / "no-local-builds"
            marker.write_text("")
            env = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS", "NX_JOB_ID")}
            env.update(CMUX_NEXT_SCREEN_HELPER_BUILD="1", CMUX_NO_LOCAL_BUILDS_FILE=str(marker))
            done = subprocess.run([str(HERE / "build-screen-sharing-helper.sh"), "--check-build-allowed"], env=env,
                                  stdin=subprocess.DEVNULL, timeout=60)
            self.assertNotEqual(done.returncode, 0)


class BuildEnvTag(unittest.TestCase):
    """A tree cut before cmux#83703 ignores CMUX_NEXT_SCREEN_HELPER_BUILD, so the slot also names a fleet tag then."""

    def test_the_tag_is_set_only_when_the_helper_changed(self):
        src = (HERE / "loop.py").read_text(encoding="utf-8")
        block = src[src.index("if helper_source_changed(p):"):]
        block = block[:block.index("env.setdefault(\"CMUX_RELOAD_NO_GLOBAL_CLI_LINKS\"")]
        self.assertIn("CMUX_NEXT_SCREEN_HELPER_BUILD", block)
        self.assertIn("CMUX_FLEET_BUILD_TAG", block)


_FORK_CLASSES.update({"HelperSourceChanged": HelperSourceChanged, "BuildAllowed": BuildAllowed})


if __name__ == "__main__":
    unittest.main()
