"""scripts/cmux-next/cargo-locks.py: every tracked Cargo.lock is judged whatever changed, and `fix` rewrites only locks.

2026-11-10: eb4f3eb1d94 changed cmux-tui/Cargo.toml and updated cmux-tui/Cargo.lock only; the cmux-app-ffi workspace
(its own lock, cmux-tui's crates by path) went stale and every feat-cmux-next pull request went red.
"""
from __future__ import annotations

import importlib.util
import io
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
from pathlib import Path

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location(
    "git_fixture_env", os.path.join(os.path.dirname(os.path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SOURCE = Path(__file__).resolve().parents[1]
SCRIPT = SOURCE / "scripts/cmux-next/cargo-locks.py"


# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _process_gone_importlib  # noqa: E402
from os import path as _process_gone_path  # noqa: E402
import functools
import multiprocessing
_process_gone_spec = _process_gone_importlib.spec_from_file_location(
    "process_gone", _process_gone_path.join(_process_gone_path.dirname(_process_gone_path.abspath(__file__)), "process_gone.py"))
process_gone = _process_gone_importlib.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)




_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        with open("/sys/fs/cgroup/cpu.max") as fh:
            quota, period = fh.read().split()[:2]
        if quota != "max":
            cpus = min(cpus, max(1, int(quota) // max(1, int(period))))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        @functools.wraps(fn)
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

        return wrapper

    return decorator


def _replay_fork_result(self, result):
    key = (type(self).__name__, self._testMethodName)
    if getattr(self, "_running_in_pool", False) or key not in _FORK_RESULTS:
        return None
    orig_result = result
    if result is None:
        result = self.defaultTestResult()
        start_run = getattr(result, "startTestRun", None)
        if start_run is not None:
            start_run()
    result.startTest(self)
    try:
        outcome = _FORK_RESULTS[key]
        if outcome is None:
            result.addSuccess(self)
        elif outcome[0] == "skip":
            result.addSkip(self, outcome[1])
        else:
            try:
                self.fail(outcome[1])
            except self.failureException:
                result.addFailure(self, sys.exc_info())
    finally:
        result.stopTest(self)
        if orig_result is None:
            stop_run = getattr(result, "stopTestRun", None)
            if stop_run is not None:
                stop_run()
    return result


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if res.unexpectedSuccesses:
        problems.extend(f"unexpected success: {test}" for test in res.unexpectedSuccesses)
    if problems:
        return item, ("fail", "\n".join(problems))
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    work = [item for item in _FORK_METHODS if not getattr(_FORK_CLASSES.get(item[0]), "__unittest_skip__", False)]
    workers = min(len(work), _usable_cpus(), 6)
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, work, chunksize=1)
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


@unittest.skipIf(shutil.which("cargo") is None, "no cargo on this host")
class CargoLocksTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is CargoLocksTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="cmux-cargo-locks-")
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name)
        cargo_home = tempfile.TemporaryDirectory(prefix="cmux-cargo-home-")
        self.addCleanup(cargo_home.cleanup)
        self.env = git_fixture_env.fixture_env({
            **os.environ, "CARGO_HOME": cargo_home.name, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "F", "GIT_AUTHOR_EMAIL": "f@e",
            "GIT_COMMITTER_NAME": "F", "GIT_COMMITTER_EMAIL": "f@e"})
        git_fixture_env.init_repo(self.repo, env=self.env)
        # Two workspaces: core (crates a and b) and ffi, its own workspace, which builds a by path.
        self.write("core/Cargo.toml", '[workspace]\nmembers = ["a", "b"]\nresolver = "2"\n')
        for name in ("a", "b"):
            self.write(f"core/{name}/Cargo.toml", f'[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n')
            self.write(f"core/{name}/src/lib.rs", "")
        self.write("ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\na = { path = "../core/a" }\n\n[workspace]\n')
        self.write("ffi/src/lib.rs", "")
        for root in ("core", "ffi"):
            self.cargo(root, "generate-lockfile", "--offline")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")

    def write(self, relative, text):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env, check=True, capture_output=True,
                              text=True).stdout

    def cargo(self, root, *args):
        done = subprocess.run(["cargo", *args], cwd=self.repo / root, env=self.env, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)

    def locks(self, mode):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), mode, "--repo", str(self.repo)], env=self.env,
                              capture_output=True, text=True)

    def break_ffi(self):
        """a gains a dependency; only core's lock follows (what eb4f3eb1d94 did)."""
        self.write("core/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\nb = { path = "../b" }\n')
        self.cargo("core", "metadata", "--offline", "--format-version", "1")
        self.git("add", "-A")
        self.git("commit", "-qm", "a uses b")

    @_fork_case("CargoLocksTests")
    def test_matching_locks_pass(self):
        result = self.locks("check")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("2 workspaces, 0 stale", result.stderr)

    @_fork_case("CargoLocksTests")
    def test_optional_dependency_is_not_an_orphan(self):
        self.write("ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\na = { path = "../core/a" }\n'
                   'b = { path = "../core/b", optional = true }\n\n[workspace]\n')
        self.cargo("ffi", "generate-lockfile", "--offline")

        result = self.locks("check")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("2 workspaces, 0 stale", result.stderr)

    @_fork_case("CargoLocksTests")
    def test_a_manifest_change_in_one_workspace_fails_the_other_workspaces_lock(self):
        self.break_ffi()

        result = self.locks("check")

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("stale: ffi/Cargo.lock: does not match its manifests", result.stdout)
        self.assertNotIn("core/Cargo.lock", result.stdout)

    @_fork_case("CargoLocksTests")
    def test_fix_rewrites_only_the_stale_lock_and_then_the_check_passes(self):
        self.break_ffi()

        fixed = self.locks("fix")

        self.assertEqual(fixed.returncode, 0, fixed.stdout + fixed.stderr)
        self.assertIn("fixed: ffi/Cargo.lock", fixed.stdout)
        self.assertEqual(self.git("status", "--porcelain").split(), ["M", "ffi/Cargo.lock"])
        self.assertEqual(self.locks("check").returncode, 0)

    def drop_crate_b(self):
        """b leaves core's workspace and its directory goes; core's lock still lists it (cmux#57348: cmux-coderouter
        stayed in cmux-tui/Cargo.lock after its crate was deleted, and `cargo update --locked` passed)."""
        self.write("core/Cargo.toml", '[workspace]\nmembers = ["a"]\nresolver = "2"\n')
        self.git("rm", "-rq", "core/b")
        self.git("add", "-A")
        self.git("commit", "-qm", "drop b")

    @_fork_case("CargoLocksTests")
    def test_a_lock_entry_for_a_crate_no_manifest_names_is_stale(self):
        self.drop_crate_b()
        self.assertIn('name = "b"', (self.repo / "core/Cargo.lock").read_text())

        result = self.locks("check")

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("stale: core/Cargo.lock: does not match its manifests (lists packages its manifests no "
                      "longer resolve: b 0.1.0)", result.stdout)
        self.assertNotIn("ffi/Cargo.lock", result.stdout)

    @_fork_case("CargoLocksTests")
    def test_a_lock_entry_for_an_optional_dependency_behind_a_feature_is_not_stale(self):
        """2026-11-27: cmux-tui's lock lists wasmtime and dhat, cmux-rd-host's rav1e, all optional dependencies behind
        features no default turns on; `cargo metadata` without --all-features left them out of the resolve and every
        lock that holds one was called stale, though `cargo update --workspace` keeps them (and fix could not)."""
        self.write("ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\na = { path = "../core/a" }\nb = { path = "../core/b", optional = true }\n\n'
                   '[features]\nextra = ["dep:b"]\n\n[workspace]\n')
        self.cargo("ffi", "generate-lockfile", "--offline")
        self.assertIn('name = "b"', (self.repo / "ffi/Cargo.lock").read_text())
        self.git("add", "-A")
        self.git("commit", "-qm", "ffi gains an optional b")

        result = self.locks("check")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("2 workspaces, 0 stale", result.stderr)

    @_fork_case("CargoLocksTests")
    def test_fix_drops_the_orphaned_entry(self):
        self.drop_crate_b()

        fixed = self.locks("fix")

        self.assertEqual(fixed.returncode, 0, fixed.stdout + fixed.stderr)
        self.assertIn("fixed: core/Cargo.lock", fixed.stdout)
        self.assertNotIn('name = "b"', (self.repo / "core/Cargo.lock").read_text())
        self.assertEqual(self.locks("check").returncode, 0)

    @_fork_case("CargoLocksTests")
    def test_an_optional_dependency_the_lock_lists_is_not_an_orphan(self):
        """ffi takes a only behind a feature; the lock lists a (cargo locks every feature's dependencies), and
        cargo metadata's default-feature resolve leaves it out. cmux#57506 called it an orphan and refused every push
        into cmux-next-ios/rust (cmux-mobile-tailnet's `tsnet`) and cmux-tui (wasmtime, dhat)."""
        self.write("ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\na = { path = "../core/a", optional = true }\n\n[features]\nwith-a = ["dep:a"]\n'
                   '\n[workspace]\n')
        self.cargo("ffi", "generate-lockfile", "--offline")
        self.git("add", "-A")
        self.git("commit", "-qm", "a behind a feature")
        self.assertIn('name = "a"', (self.repo / "ffi/Cargo.lock").read_text())

        result = self.locks("check")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("stale", result.stdout)

    @_fork_case("CargoLocksTests")
    def test_a_deleted_crate_a_stale_lock_edge_still_lists_is_an_orphan(self):
        """The lock from before cmux#57348's fix still had acpmux list cmux-coderouter; a walk through that edge
        called the deleted crate reachable. b is gone from every manifest, a's lock entry still names it."""
        self.drop_crate_b()
        lock = self.repo / "core/Cargo.lock"
        text = lock.read_text()
        lock.write_text(text.replace('name = "a"\nversion = "0.1.0"\n', 'name = "a"\nversion = "0.1.0"\n'
                                     'dependencies = [\n "b",\n]\n'))
        self.assertIn('dependencies = [\n "b",', lock.read_text())
        self.git("add", "-A")
        self.git("commit", "-qm", "a's lock entry still names b")

        result = self.locks("check")

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("lists packages its manifests no longer resolve: b 0.1.0", result.stdout)

    @_fork_case("CargoLocksTests")
    def test_fix_with_nothing_stale_changes_nothing(self):
        fixed = self.locks("fix")

        self.assertEqual(fixed.returncode, 0, fixed.stdout + fixed.stderr)
        self.assertEqual(fixed.stdout.strip(), "")
        self.assertEqual(self.git("status", "--porcelain"), "")



class StaleSpellingTests(unittest.TestCase):
    """Both of cargo's stale-lock spellings under --locked are stale, never unchecked (router review F1 on #40921)."""

    @classmethod
    def setUpClass(cls):
        if cls is StaleSpellingTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("StaleSpellingTests")
    def test_judge_reads_both_spellings(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("cargo_locks", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        spellings = (
            "error: cannot update the lock file /w/Cargo.lock because --locked was passed to prevent this",
            "error: the lock file /w/Cargo.lock needs to be updated but --locked was passed to prevent this",
            "error: cannot create the lock file /w/Cargo.lock because --locked was passed to prevent this",
        )
        for message in spellings:
            with self.subTest(message=message):
                module.cargo = lambda args, cwd, env, message=message, **_: (101, message + "\n")
                self.assertEqual(module.judge(Path("/w"), "", {}), ("stale", ""))
        module.cargo = lambda args, cwd, env, **_: (101, "error: failed to get `x` as a dependency\n")
        self.assertEqual(module.judge(Path("/w"), "", {})[0], "unchecked")


class CiIsStrictTests(unittest.TestCase):
    """CI is the backstop: its lock check runs with --strict, so an unchecked workspace is red (router review F1 on
    #41009: a pinned toolchain or a registry error left a workspace unchecked and the step passed)."""

    @classmethod
    def setUpClass(cls):
        if cls is CiIsStrictTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("CiIsStrictTests")
    def test_rust_workspaces_runs_the_check_strict(self):
        workflow = (SOURCE / ".github/workflows/rust-workspaces.yml").read_text()
        runs = [line for line in workflow.splitlines() if "cargo-locks.py check" in line]
        self.assertTrue(runs)
        for line in runs:
            self.assertIn("--strict", line)


STALE_MESSAGE = "error: cannot update the lock file {lock} because --locked was passed to prevent this\n"
ROOTS = ("core", "core/inner", "core/vendored", "ffi", "other")
OFFLINE_MISS = "error: no matching package named `serde` found\nattempting to make an HTTP request, but --offline was specified\n"


class BusyFixture(unittest.TestCase):
    """A busy or cold runner makes the lock check slower, never red (cmux#41586, run 43124136001, 2026-11-12).

    On a 2-vCPU runner with an empty cargo home, the check ran eight `cargo update --locked` resolves at once; cargo
    holds its package cache lock for a whole resolve, so they queued on it and each one's 120 s limit counted the
    queue. Five workspaces timed out, 0 were stale, and --strict made the step red on a pull request that changes no
    Rust. The fake cargo here (cargo-locks.py's `cargo` function) needs no toolchain: each workspace answers ok,
    stale, slow (times out under the first limit, resolves under a longer one) or hang (always times out).
    """

    def setUp(self):
        spec = importlib.util.spec_from_file_location("cargo_locks_busy", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        temporary = tempfile.TemporaryDirectory(prefix="cmux-cargo-locks-busy-")
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name)
        self.env = git_fixture_env.fixture_env({
            **os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "F", "GIT_AUTHOR_EMAIL": "f@e",
            "GIT_COMMITTER_NAME": "F", "GIT_COMMITTER_EMAIL": "f@e"})
        git_fixture_env.init_repo(self.repo, env=self.env)
        # core (crate a), ffi (its own workspace, a by path) and other (no path to either).
        self.write("core/Cargo.toml", '[workspace]\nmembers = ["a"]\nresolver = "2"\n')
        self.write("core/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n')
        self.write("ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[lib]\npath = "src/lib.rs"\n\n[dependencies]\na = { path = "../core/a" }\n\n[workspace]\n')
        self.write("other/Cargo.toml", '[package]\nname = "other"\nversion = "0.1.0"\nedition = "2021"\n\n[workspace]\n')
        # Inside core's tree but not core's: inner has a [workspace] of its own (as cmux-tui/crates/cmux-app-ffi
        # does), and vendored is in core's `exclude` (as cmux-tui/crates/cmux-rd-host is). Each has its own lock.
        self.write("core/Cargo.toml", '[workspace]\nmembers = ["a"]\nexclude = ["vendored"]\nresolver = "2"\n')
        self.write("core/inner/Cargo.toml",
                   '[package]\nname = "inner"\nversion = "0.1.0"\nedition = "2021"\n\n[workspace]\n')
        self.write("core/vendored/Cargo.toml", '[package]\nname = "vendored"\nversion = "0.1.0"\nedition = "2021"\n')
        for root in ROOTS:
            self.write(f"{root}/Cargo.lock", "version = 4\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.behaviour = dict.fromkeys(ROOTS, "ok")
        # Seconds the fake resolves take: a hung one uses up its whole limit. The check reads its clock through
        # cargo-locks.py's `clock`, so no test waits for real.
        self.now = 0.0
        self.module.clock = lambda: self.now
        self.calls: list[tuple[str, bool, float]] = []
        self.metadata_calls: dict[str, list[bool]] = {}
        self.running = 0
        self.most_running = 0
        self.lock = threading.Lock()
        self.module.cargo = self.fake_cargo
        patcher = unittest.mock.patch.object(
            self.module.shutil, "which", lambda name: "/fake/cargo" if name == "cargo" else None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def write(self, relative, text):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], env=self.env, check=True, capture_output=True,
                              text=True).stdout

    def commit(self, relative, text):
        self.write(relative, text)
        self.git("add", "-A")
        self.git("commit", "-qm", f"change {relative}")

    def fake_cargo(self, args, cwd, env, timeout=None, out=None, **_):
        if args[0] == "metadata":
            # Kept out of self.calls, which counts the resolves (`cargo update`) and their limits.
            root = Path(cwd).relative_to(self.repo).as_posix()
            self.metadata_calls.setdefault(root, []).append("--offline" in args)
            code, err = self.fake_cargo_call(args, cwd, timeout, record=False)
        else:
            code, err = self.fake_cargo_call(args, cwd, timeout)
        if code == 0 and args[0] == "metadata" and out is not None:
            out.append('{"packages": []}')  # the fixture's locks list no packages
        return code, err

    def fake_cargo_call(self, args, cwd, timeout, record=True):
        limit = 120 if timeout is None else timeout
        root = Path(cwd).relative_to(self.repo).as_posix()
        offline = "--offline" in args
        with self.lock:
            if record:
                self.calls.append((root, offline, limit))
            if not offline:
                self.running += 1
                self.most_running = max(self.most_running, self.running)
        try:
            if not offline:
                time.sleep(0.02)  # sleep-ok: a resolve that takes a moment, the window a parallel resolve would overlap in
            kind = self.behaviour[root]
            if kind == "stale-hang":
                # Stale under --locked; the rewrite `fix` runs (no --locked) hangs for its whole limit.
                if "--locked" in args:
                    return 101, STALE_MESSAGE.format(lock=Path(cwd) / "Cargo.lock")
                with self.lock:
                    self.now += limit
                return 124, f"timed out after {limit:g}s"
            if kind == "stale":
                return 101, STALE_MESSAGE.format(lock=Path(cwd) / "Cargo.lock")
            if kind == "ok":
                return 0, ""
            if kind in ("metadata-cold", "metadata-broken"):
                # `cargo update --locked` resolves from the index alone; `cargo metadata --all-features` needs every
                # crate's source, which a cold cargo home lacks offline (and a broken registry lacks either way).
                if args[0] != "metadata" or (kind == "metadata-cold" and not offline):
                    return 0, ""
                return 101, OFFLINE_MISS if offline else "error: failed to download from `https://index.crates.io`\n"
            if offline:
                return 101, OFFLINE_MISS
            if kind == "slow" and limit > 120:
                with self.lock:
                    self.now += 121
                return 0, ""
            with self.lock:
                self.now += limit
            return 124, f"timed out after {limit:g}s"
        finally:
            if not offline:
                with self.lock:
                    self.running -= 1

    def run_check(self, *extra):
        out, err = io.StringIO(), io.StringIO()
        with unittest.mock.patch.object(sys, "stdout", out), unittest.mock.patch.object(sys, "stderr", err):
            code = self.module.main(["check", "--repo", str(self.repo), "--strict", *extra])
        return code, out.getvalue() + err.getvalue()

    def network_limits(self, root):
        return [limit for name, offline, limit in self.calls if name == root and not offline]



class BusyRunnerTests(BusyFixture):
    """The busy-runner cases (BusyFixture's docstring)."""

    @classmethod
    def setUpClass(cls):
        if cls is BusyRunnerTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("BusyRunnerTests")
    def test_a_cold_cache_metadata_miss_is_judged_with_the_network(self):
        """Mango on cmux#60140, 2026-11-27: orphans() returned [] when `cargo metadata` failed, so on a host without
        the crates cached the check passed without checking anything. The offline miss now leaves the workspace to
        the network pass, which fetches and judges it."""
        self.behaviour["other"] = "metadata-cold"

        code, output = self.run_check()

        self.assertEqual(code, 0, output)
        self.assertIn("0 unchecked", output)
        self.assertEqual(self.metadata_calls["other"], [True, False])

    @_fork_case("BusyRunnerTests")
    def test_a_workspace_cargo_metadata_cannot_resolve_is_unchecked_never_ok(self):
        self.behaviour["other"] = "metadata-broken"

        code, output = self.run_check()

        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: other (cargo metadata --format-version 1 --all-features --locked failed: "
                      "error: failed to download", output)

    @_fork_case("BusyRunnerTests")
    def test_a_stale_lock_still_fails(self):
        self.behaviour["ffi"] = "stale"
        self.behaviour["other"] = "hang"

        code, output = self.run_check()

        self.assertEqual(code, 1, output)
        self.assertIn("stale: ffi/Cargo.lock", output)

    @_fork_case("BusyRunnerTests")
    def test_a_timed_out_workspace_the_change_does_not_touch_warns(self):
        self.commit("README.md", "docs only\n")
        self.behaviour["other"] = "hang"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 0, output)
        self.assertIn("other", output)
        self.assertRegex(output, r"warning:.*other")
        # Retried once with a longer limit before it is let through.
        limits = self.network_limits("other")
        self.assertEqual(len(limits), 2, self.calls)
        self.assertGreater(limits[1], limits[0])

    @_fork_case("BusyRunnerTests")
    def test_a_timed_out_workspace_the_change_touches_fails(self):
        self.commit("core/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.2.0"\nedition = "2021"\n')
        self.behaviour["ffi"] = "hang"  # ffi reaches core/a by path

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: ffi", output)
        self.assertEqual(len(self.network_limits("ffi")), 2, self.calls)

    @_fork_case("BusyRunnerTests")
    def test_a_slow_workspace_the_change_touches_is_retried_to_completion(self):
        self.commit("other/Cargo.toml",
                    '[package]\nname = "other"\nversion = "0.2.0"\nedition = "2021"\n\n[workspace]\n')
        self.behaviour["other"] = "slow"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 0, output)
        self.assertNotIn("unchecked:", output)
        self.assertEqual(len(self.network_limits("other")), 2, self.calls)

    @_fork_case("BusyRunnerTests")
    def test_with_no_base_every_timed_out_workspace_still_fails(self):
        self.behaviour["other"] = "hang"

        code, output = self.run_check()

        self.assertEqual(code, 2, output)

    @_fork_case("BusyRunnerTests")
    def test_network_resolves_run_one_at_a_time(self):
        """cargo's package cache lock serializes resolves anyway; run in parallel, the queue eats each limit."""
        self.behaviour = dict.fromkeys(ROOTS, "slow")

        code, output = self.run_check("--jobs", "8", "--base", self.base)

        self.assertEqual(code, 0, output)
        self.assertEqual(self.most_running, 1, self.calls)


class NestedWorkspaceTests(BusyFixture):
    """A workspace's tree is not all its own: a Cargo.toml below it with a [workspace] of its own, or in its
    `exclude`, is another workspace (cmux#41742 review F1: a change only in cmux-tui/crates/cmux-app-ffi counted as
    touching cmux-tui, so cmux-tui's timeout failed CI instead of warning)."""

    @classmethod
    def setUpClass(cls):
        if cls is NestedWorkspaceTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("NestedWorkspaceTests")
    def test_a_change_in_a_nested_workspace_does_not_touch_the_outer_one(self):
        self.commit("core/inner/Cargo.toml",
                    '[package]\nname = "inner"\nversion = "0.2.0"\nedition = "2021"\n\n[workspace]\n')
        self.behaviour["core"] = "hang"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 0, output)
        self.assertRegex(output, r"warning:.*cargo-locks: core timed out")

    @_fork_case("NestedWorkspaceTests")
    def test_a_change_in_an_excluded_package_does_not_touch_the_workspace_that_excludes_it(self):
        self.commit("core/vendored/Cargo.toml",
                    '[package]\nname = "vendored"\nversion = "0.2.0"\nedition = "2021"\n')
        self.behaviour["core"] = "hang"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 0, output)
        self.assertRegex(output, r"warning:.*cargo-locks: core timed out")

    @_fork_case("NestedWorkspaceTests")
    def test_the_nested_workspace_itself_is_still_touched(self):
        self.commit("core/inner/Cargo.toml",
                    '[package]\nname = "inner"\nversion = "0.2.0"\nedition = "2021"\n\n[workspace]\n')
        self.behaviour["core/inner"] = "hang"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: core/inner", output)

    @_fork_case("NestedWorkspaceTests")
    def test_a_change_in_the_outer_workspace_still_touches_it(self):
        self.commit("core/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.2.0"\nedition = "2021"\n')
        self.behaviour["core"] = "hang"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: core", output)

    @_fork_case("NestedWorkspaceTests")
    def test_a_change_in_a_member_beside_the_root_touches_it(self):
        """A member outside the root's tree with no path dependency on it (cmux-app-ffi's workspace takes in
        ../cmux-rd-ffi and its siblings) shares the root's lock."""
        self.write("ffi/Cargo.toml", '[package]\nname = "ffi"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[lib]\npath = "src/lib.rs"\n\n[dependencies]\na = { path = "../core/a" }\n\n'
                   '[workspace]\nmembers = ["../ffi-side"]\n')
        self.write("ffi-side/Cargo.toml", '[package]\nname = "side"\nversion = "0.1.0"\nedition = "2021"\n'
                   'workspace = "../ffi"\n')
        self.git("add", "-A")
        self.git("commit", "-qm", "sibling member")
        base = self.git("rev-parse", "HEAD").strip()
        self.commit("ffi-side/Cargo.toml", '[package]\nname = "side"\nversion = "0.2.0"\nedition = "2021"\n'
                    'workspace = "../ffi"\n')
        self.behaviour["ffi"] = "hang"

        code, output = self.run_check("--base", base)

        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: ffi", output)

    @_fork_case("NestedWorkspaceTests")
    def test_a_nested_workspace_reached_by_path_is_still_followed(self):
        """Another workspace that uses a package inside the nested one by path is touched by a change there."""
        self.commit("other/Cargo.toml", '[package]\nname = "other"\nversion = "0.1.0"\nedition = "2021"\n\n'
                    '[dependencies]\ninner = { path = "../core/inner" }\n\n[workspace]\n')
        self.base = self.git("rev-parse", "HEAD").strip()
        self.commit("core/inner/Cargo.toml",
                    '[package]\nname = "inner"\nversion = "0.2.0"\nedition = "2021"\n\n[workspace]\n')
        self.behaviour["other"] = "hang"

        code, output = self.run_check("--base", self.base)

        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: other", output)


class InheritedPathTests(BusyFixture):
    """A `{ workspace = true }` dependency is the path its workspace's [workspace.dependencies] names: a change there
    touches every workspace that reaches it (cmux#41767 review: cmux-next-ios/rust reaches cmux-tui crates that way,
    so a change to a shared crate left it "untouched" and its timeout warned instead of failing). Here `other` plays
    cmux-next-ios/rust and `core` cmux-tui; `other` hangs, and every row must fail."""

    @classmethod
    def setUpClass(cls):
        if cls is InheritedPathTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    CORE = '[workspace]\nmembers = ["a", "b"]\nexclude = ["vendored"]\nresolver = "2"\n\n[workspace.dependencies]\n'

    def reaches(self, other_dependencies: str, core_dependencies: str = "", a_dependencies: str = "",
                extra: dict[str, str] | None = None) -> None:
        """Commits the shape as the new base: OTHER's [workspace.dependencies], CORE's, and crate a's."""
        self.write("other/Cargo.toml", '[package]\nname = "other"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\na = { workspace = true }\n\n[workspace]\n\n[workspace.dependencies]\n'
                   + other_dependencies)
        self.write("core/Cargo.toml", self.CORE + core_dependencies)
        self.write("core/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n\n'
                   '[dependencies]\n' + a_dependencies)
        for relative, text in (extra or {}).items():
            self.write(relative, text)
        self.git("add", "-A")
        self.git("commit", "-qm", "shape")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.behaviour["other"] = "hang"

    def assert_fails(self, changed: str, text: str) -> None:
        self.commit(changed, text)
        code, output = self.run_check("--base", self.base)
        self.assertEqual(code, 2, output)
        self.assertIn("unchecked: other", output)

    @_fork_case("InheritedPathTests")
    def test_a_change_to_a_shared_crate_it_inherits_touches_it(self):
        """The review's row: a cmux-tui crate changes and cmux-next-ios/rust, which names it in its
        [workspace.dependencies], times out."""
        self.reaches('a = { path = "../core/a" }\n')
        self.assert_fails("core/a/Cargo.toml", '[package]\nname = "a"\nversion = "0.2.0"\nedition = "2021"\n')

    @_fork_case("InheritedPathTests")
    def test_a_path_the_shared_crate_inherits_from_its_own_workspace_touches_it(self):
        """Two hops: a inherits `shared` from core's [workspace.dependencies], a path outside core's tree."""
        self.reaches('a = { path = "../core/a" }\n', core_dependencies='shared = { path = "../shared" }\n',
                     a_dependencies="shared = { workspace = true }\n",
                     extra={"shared/Cargo.toml": '[package]\nname = "shared"\nversion = "0.1.0"\nedition = "2021"\n'})
        self.assert_fails("shared/Cargo.toml", '[package]\nname = "shared"\nversion = "0.2.0"\nedition = "2021"\n')

    @_fork_case("InheritedPathTests")
    def test_an_inherited_path_into_a_nested_workspace_touches_it(self):
        """a inherits `inner` from core, and inner has a [workspace] of its own inside core's tree."""
        self.reaches('a = { path = "../core/a" }\n', core_dependencies='inner = { path = "inner" }\n',
                     a_dependencies="inner = { workspace = true }\n")
        self.assert_fails("core/inner/Cargo.toml",
                          '[package]\nname = "inner"\nversion = "0.2.0"\nedition = "2021"\n\n[workspace]\n')

    @_fork_case("InheritedPathTests")
    def test_a_sibling_member_the_shared_crate_uses_is_followed_out_of_the_tree(self):
        """a uses its sibling b by path, and b uses ext outside core's tree: b is in core's tree but still read."""
        self.reaches('a = { path = "../core/a" }\n', a_dependencies='b = { path = "../b" }\n',
                     extra={"core/b/Cargo.toml": '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2021"\n\n'
                            '[dependencies]\next = { path = "../../ext" }\n',
                            "ext/Cargo.toml": '[package]\nname = "ext"\nversion = "0.1.0"\nedition = "2021"\n'})
        self.assert_fails("ext/Cargo.toml", '[package]\nname = "ext"\nversion = "0.2.0"\nedition = "2021"\n')

    @_fork_case("InheritedPathTests")
    def test_a_patched_crates_inherited_path_touches_the_workspace_that_patches_it(self):
        """other patches pz by path (as cmux-next-ios/rust patches smoltcp), and pz inherits q from its own
        [workspace.dependencies]."""
        self.reaches('a = { path = "../core/a" }\n\n[patch.crates-io]\npz = { path = "../pz" }\n', extra={
            "pz/Cargo.toml": '[package]\nname = "pz"\nversion = "0.1.0"\nedition = "2021"\n\n[workspace]\n\n'
                             '[workspace.dependencies]\nq = { path = "../q" }\n\n[dependencies]\nq = { workspace = true }\n',
            "q/Cargo.toml": '[package]\nname = "q"\nversion = "0.1.0"\nedition = "2021"\n'})
        self.assert_fails("q/Cargo.toml", '[package]\nname = "q"\nversion = "0.2.0"\nedition = "2021"\n')

    @_fork_case("InheritedPathTests")
    def test_an_inherited_dependency_with_no_path_reaches_nothing(self):
        """A registry dependency inherited from core is not a path: a change elsewhere still only warns."""
        self.reaches('a = { path = "../core/a" }\n', core_dependencies='serde = "1"\n',
                     a_dependencies="serde = { workspace = true }\n",
                     extra={"shared/Cargo.toml": '[package]\nname = "shared"\nversion = "0.1.0"\nedition = "2021"\n'})
        self.commit("shared/Cargo.toml", '[package]\nname = "shared"\nversion = "0.2.0"\nedition = "2021"\n')
        code, output = self.run_check("--base", self.base)
        self.assertEqual(code, 0, output)
        self.assertRegex(output, r"warning:.*cargo-locks: other timed out")


class FixSharesTheDeadlineTests(BusyFixture):
    """--deadline bounds the whole run, `fix`'s rewrites and their re-checks included (cmux#41767 review F3: the
    deadline stopped at check(), and `fix --deadline 1.1` ran 1.44 s)."""

    @classmethod
    def setUpClass(cls):
        if cls is FixSharesTheDeadlineTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def run_fix(self, *extra):
        out, err = io.StringIO(), io.StringIO()
        with unittest.mock.patch.object(sys, "stdout", out), unittest.mock.patch.object(sys, "stderr", err):
            code = self.module.main(["fix", "--repo", str(self.repo), *extra])
        return code, out.getvalue() + err.getvalue()

    @_fork_case("FixSharesTheDeadlineTests")
    def test_a_hanging_rewrite_stops_at_the_deadline(self):
        self.behaviour["core"] = "stale-hang"

        code, output = self.run_fix("--deadline", "150")

        self.assertEqual(code, 0, output)
        self.assertLessEqual(self.now, 150, f"fix ran {self.now:g}s past a 150s deadline: {self.calls}")
        self.assertIn("left: core/Cargo.lock", output)

    @_fork_case("FixSharesTheDeadlineTests")
    def test_no_base_fix_keeps_the_default_deadline(self):
        """The base autofix runs `fix` with no base and no --deadline: NO_BASE_DEADLINE bounds it too."""
        self.behaviour["core"] = "stale-hang"
        self.behaviour["ffi"] = "stale-hang"

        code, output = self.run_fix()

        self.assertEqual(code, 0, output)
        self.assertLessEqual(self.now, self.module.NO_BASE_DEADLINE, f"fix ran {self.now:g}s: {self.calls}")


class CargoStopsItsWholeGroupTests(unittest.TestCase):
    """cargo() on a timeout leaves nothing of cargo's process group running (cmux#41767 review F1: after SIGTERM the
    cleanup stopped once cargo exited, so a child that ignored SIGTERM and closed stderr survived). Real processes:
    a fake `cargo` on PATH whose child does exactly that."""

    @classmethod
    def setUpClass(cls):
        if cls is CargoStopsItsWholeGroupTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    STUBBORN = (
        "import os, signal, sys, time\n"
        "path = os.environ['STUBBORN_PID']\n"
        "if os.fork() == 0:\n"
        "    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        "    with open(path + '.tmp', 'w') as out:\n"
        "        out.write(str(os.getpid()))\n"
        "    os.replace(path + '.tmp', path)\n"
        "    for fd in (0, 1, 2):\n"
        "        os.close(fd)\n"
        "    time.sleep(60)\n"
        "    os._exit(0)\n"
        "while not os.path.exists(path):\n"
        "    time.sleep(0.01)\n"
        "time.sleep(60)\n")

    def setUp(self):
        spec = importlib.util.spec_from_file_location("cargo_locks_group", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        temporary = tempfile.TemporaryDirectory(prefix="cmux-cargo-locks-group-")
        self.addCleanup(temporary.cleanup)
        self.tmp = Path(temporary.name)
        (self.tmp / "bin").mkdir()
        cargo = self.tmp / "bin" / "cargo"
        cargo.write_text(f"#!{sys.executable}\n" + self.STUBBORN)
        cargo.chmod(0o755)
        self.pid_file = self.tmp / "child.pid"
        self.addCleanup(self.stop_child)

    def child(self) -> int:
        return int(self.pid_file.read_text()) if self.pid_file.exists() else 0

    def stop_child(self):
        if self.child():
            try:
                os.kill(self.child(), 9)  # only the child this test's fake cargo started
            except (ProcessLookupError, PermissionError):
                pass

    @_fork_case("CargoStopsItsWholeGroupTests")
    def test_a_child_that_ignores_sigterm_and_closes_stderr_is_killed(self):
        env = {**os.environ, "PATH": f"{self.tmp / 'bin'}:{os.environ['PATH']}", "STUBBORN_PID": str(self.pid_file)}

        code, _ = self.module.cargo(["update", "--workspace", "--locked"], self.tmp, env, timeout=1)

        self.assertEqual(code, 124)
        self.assertTrue(self.child(), "the fake cargo's child never started")
        self.assertTrue(process_gone.died(self.child()), "cargo's child ignored SIGTERM and outlived the timeout")


def gate_lock_check_timeout() -> float:
    """The pre-push gate's outer limit on the lock check, read from prepush-gate.py's cargo_lock_drift: the
    `timeout=` of its run(...) call, a number or a module-level name for one."""
    import ast
    tree = ast.parse((SOURCE / "scripts/cmux-next/prepush-gate.py").read_text())
    constants = {target.id: node.value.value for node in tree.body if isinstance(node, ast.Assign)
                 and isinstance(node.value, ast.Constant) for target in node.targets if isinstance(target, ast.Name)}
    function = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "cargo_lock_drift")
    for node in ast.walk(function):
        if isinstance(node, ast.Call) and getattr(node.func, "id", "") == "run":
            for keyword in node.keywords:
                if keyword.arg == "timeout":
                    value = keyword.value
                    return float(value.value if isinstance(value, ast.Constant) else constants[value.id])
    raise AssertionError("cargo_lock_drift runs the lock check with no timeout")


class NoBaseBudgetTests(BusyFixture):
    """With no --base the check still ends inside its callers' outer limits (cmux#41742 review F2: the budget was
    off with no base, so serial network resolves could run past the pre-push gate's own limit on the check, and the
    gate then skipped the lock check entirely)."""

    @classmethod
    def setUpClass(cls):
        if cls is NoBaseBudgetTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    def lenient(self, *extra):
        out, err = io.StringIO(), io.StringIO()
        with unittest.mock.patch.object(sys, "stdout", out), unittest.mock.patch.object(sys, "stderr", err):
            code = self.module.main(["check", "--repo", str(self.repo), *extra])
        return code, out.getvalue() + err.getvalue()

    @_fork_case("NoBaseBudgetTests")
    def test_slow_resolves_with_no_base_finish_inside_the_gates_limit(self):
        """As the gate runs it: no --base, no --strict, and every workspace's network resolve hangs."""
        self.behaviour = dict.fromkeys(ROOTS, "hang")

        code, output = self.lenient()

        self.assertEqual(code, 0, output)
        self.assertLess(self.now, gate_lock_check_timeout(), (output, self.calls))
        self.assertIn("unchecked: other", output)

    @_fork_case("NoBaseBudgetTests")
    def test_the_deadline_the_gate_passes_is_kept(self):
        self.behaviour = dict.fromkeys(ROOTS, "hang")

        code, output = self.lenient("--deadline", "150")

        self.assertEqual(code, 0, output)
        self.assertLessEqual(self.now, 150, (output, self.calls))

    @_fork_case("NoBaseBudgetTests")
    def test_strict_with_no_base_stays_inside_the_budget_and_fails(self):
        self.behaviour = dict.fromkeys(ROOTS, "hang")

        code, output = self.run_check()

        self.assertEqual(code, 2, output)
        self.assertLess(self.now, gate_lock_check_timeout(), (output, self.calls))

    @_fork_case("NoBaseBudgetTests")
    def test_quick_resolves_with_no_base_are_all_judged(self):
        self.behaviour["ffi"] = "stale"

        code, output = self.lenient()

        self.assertEqual(code, 1, output)
        self.assertIn("stale: ffi/Cargo.lock", output)
        self.assertNotIn("unchecked:", output)

    @_fork_case("NoBaseBudgetTests")
    def test_the_gate_passes_a_deadline_below_its_own_limit(self):
        import ast
        tree = ast.parse((SOURCE / "scripts/cmux-next/prepush-gate.py").read_text())
        function = next(node for node in tree.body
                        if isinstance(node, ast.FunctionDef) and node.name == "cargo_lock_drift")
        source = ast.unparse(function)
        self.assertIn("'--deadline'", source)


class SharedDeadlineTests(BusyFixture):

    @classmethod
    def setUpClass(cls):
        if cls is SharedDeadlineTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("SharedDeadlineTests")
    def test_update_and_metadata_share_the_absolute_deadline(self):
        calls = []

        def cargo(args, cwd, env, timeout, out=None):
            calls.append((args[0], timeout))
            if args[0] == "update":
                self.now += 80
                return 0, ""
            self.now += timeout
            return 124, "timed out waiting for metadata"

        self.module.cargo = cargo
        results = self.module.check(self.repo, jobs=1, deadline=100)
        self.assertEqual(self.now, 100, calls)
        self.assertEqual(calls, [("update", 100), ("metadata", 20)])
        self.assertTrue(all(verdict == "timeout" for verdict, _ in results.values()))
        self.assertEqual(set(results), set(ROOTS))

    @_fork_case("SharedDeadlineTests")
    def test_touched_workspace_runs_first_without_dropping_other_locks(self):
        results = self.module.check(self.repo, jobs=1, touched={"other"}, deadline=100)
        self.assertEqual(self.calls[0][0], "other")
        self.assertEqual(set(results), set(ROOTS))
        self.assertEqual(len(self.calls), len(ROOTS))


class ManifestScanTests(BusyFixture):

    @classmethod
    def setUpClass(cls):
        if cls is ManifestScanTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def setUp(self):
        super().setUp()
        for root in ROOTS:
            self.write(f"{root}/Cargo.lock", 'version = 4\n[[package]]\nname = "a"\nversion = "0.1.0"\n')

        def cargo(args, cwd, env, timeout, out=None):
            if args[0] == "metadata":
                out.append('{"packages": [{"name": "a", "version": "0.1.0"}]}')
            return 0, ""

        self.module.cargo = cargo

    @_fork_case("ManifestScanTests")
    def test_manifest_scan_is_once_per_run_including_concurrent_workspaces(self):
        with unittest.mock.patch.object(self.module, "manifest_names", return_value={"a"}) as names:
            for invocation in range(1, 3):
                results = self.module.check(self.repo, jobs=len(ROOTS), deadline=100)
                self.assertTrue(all(verdict == "ok" for verdict, _ in results.values()))
                self.assertEqual(names.call_count, invocation)

    @_fork_case("ManifestScanTests")
    def test_failed_manifest_scan_is_not_repeated_for_every_workspace(self):
        with unittest.mock.patch.object(self.module, "manifest_names", return_value=None) as names:
            self.module.check(self.repo, jobs=len(ROOTS), deadline=100)
            self.assertEqual(names.call_count, 1)

    @_fork_case("ManifestScanTests")
    def test_manifest_scan_uses_remaining_deadline(self):
        limits = []

        def names(repo, timeout=30):
            limits.append(timeout)
            self.now += timeout
            return None

        with unittest.mock.patch.object(self.module, "manifest_names", names):
            results = self.module.check(self.repo, jobs=1, deadline=10)
        self.assertEqual(limits, [10])
        self.assertEqual(self.now, 10)
        self.assertTrue(all(verdict == "timeout" for verdict, _ in results.values()))


class CiPassesTheBaseTests(unittest.TestCase):
    """The CI step names the change's base, so a timeout in a workspace the change does not touch only warns."""

    @classmethod
    def setUpClass(cls):
        if cls is CiPassesTheBaseTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)


    @_fork_case("CiPassesTheBaseTests")
    def test_rust_workspaces_passes_the_base_to_the_lock_check(self):
        workflow = (SOURCE / ".github/workflows/rust-workspaces.yml").read_text()
        runs = [line for line in workflow.splitlines() if "cargo-locks.py check" in line]
        self.assertTrue(runs)
        for line in runs:
            self.assertIn("--base", line)
        self.assertLess(workflow.index("id: base"), workflow.index("cargo-locks.py check"))


_FORK_CLASSES.update({"CargoLocksTests": CargoLocksTests, "StaleSpellingTests": StaleSpellingTests, "CiIsStrictTests": CiIsStrictTests, "BusyRunnerTests": BusyRunnerTests, "NestedWorkspaceTests": NestedWorkspaceTests, "InheritedPathTests": InheritedPathTests, "FixSharesTheDeadlineTests": FixSharesTheDeadlineTests, "CargoStopsItsWholeGroupTests": CargoStopsItsWholeGroupTests, "NoBaseBudgetTests": NoBaseBudgetTests, "SharedDeadlineTests": SharedDeadlineTests, "ManifestScanTests": ManifestScanTests, "CiPassesTheBaseTests": CiPassesTheBaseTests})


if __name__ == "__main__":
    unittest.main()
