"""tests/git_history.py against a real shallow clone: parallel history tests fetch once, and a
git lock is retried, never reported as "needs history". Only git's own lock line is a lock: a
permission failure or a remote URL with ".lock" in it fails at once (cmux#41716 review F1), and
no script or test under scripts/ or tests/ retries on a ".lock" substring of an error.

    python3 -I tests/test_git_history.py
"""

from __future__ import annotations

import atexit
import importlib.util
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import types
import unittest
import multiprocessing
import sys
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent


def _load(name: str):
    spec = importlib.util.spec_from_file_location(name, HERE / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# Loaded by path: `python3 -I` puts no script folder on sys.path.
git_fixture_env = _load("git_fixture_env")
git_history = _load("git_history")

THREADS = 8


def _git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True,
                          env=git_fixture_env.fixture_env(), stdin=subprocess.DEVNULL).stdout.strip()


_SHALLOW_TEMPLATE: list[tuple[Path, str, str, str, int]] = []


def _cleanup_shallow_template() -> None:
    pid = os.getpid()
    for base_dir, _, _, _, creator_pid in list(_SHALLOW_TEMPLATE):
        if creator_pid == pid:
            shutil.rmtree(base_dir, ignore_errors=True)


atexit.register(_cleanup_shallow_template)


def _ensure_shallow_template() -> tuple[Path, str, str, str]:
    if _SHALLOW_TEMPLATE and _SHALLOW_TEMPLATE[0][0].is_dir():
        base_dir, a, b, old_origin, _ = _SHALLOW_TEMPLATE[0]
        return base_dir, a, b, old_origin
    base_dir = Path(tempfile.mkdtemp(prefix="cmux-git-history-base-"))
    origin = git_fixture_env.init_repo(base_dir / "origin", "-b", "main")
    _git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
    shas = []
    for name in ("a", "b", "c"):
        (origin / name).write_text(name)
        _git(origin, "add", name)
        _git(origin, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", name)
        shas.append(_git(origin, "rev-parse", "HEAD"))
    a, b, _ = shas
    clone = git_fixture_env.clone_repo(f"file://{origin}", base_dir / "clone", "--depth", "1")
    assert _git(clone, "rev-parse", "--is-shallow-repository") == "true"
    assert not git_history.has_commit(clone, b, depth=2)
    _SHALLOW_TEMPLATE[:] = [(base_dir, a, b, str(origin), os.getpid())]
    return base_dir, a, b, str(origin)


def _copy_repo_file(src: str, dst: str) -> str:
    if "/objects/" in src:
        try:
            os.link(src, dst)
            return dst
        except OSError:
            pass
    return shutil.copy2(src, dst)


class ShallowClone(unittest.TestCase):
    """An origin with commits A <- B <- C and a depth-1 clone of C: B and its parent A are missing."""

    def setUp(self) -> None:
        base_dir, self.a, self.b, old_origin = _ensure_shallow_template()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        origin = root / "origin"
        self.clone = root / "clone"
        shutil.copytree(base_dir / "origin", origin, symlinks=True, copy_function=_copy_repo_file)
        shutil.copytree(base_dir / "clone", self.clone, symlinks=True, copy_function=_copy_repo_file)
        cfg = self.clone / ".git" / "config"
        cfg.write_text(cfg.read_text(encoding="utf-8").replace(old_origin, str(origin)), encoding="utf-8")

    def count_fetches(self, stderr: str | None = None) -> list[list[str]]:
        """The `git fetch`es made; with `stderr`, each fails with it (exit 128) instead of running git.

        Appends under a lock: the parallel test fetches from several threads. One helper only; a second
        `def count_fetches` in this class replaced this one and dropped the lock (scripts/cmux-next/check-test-redefinitions.py).
        """
        fetches: list[list[str]] = []
        real = git_history._git
        lock = threading.Lock()

        def counting(root, *args, **kwargs):
            if args and args[0] == "fetch":
                with lock:
                    fetches.append(list(args))
                if stderr is not None:
                    return subprocess.CompletedProcess(["git", *args], 128, stdout="", stderr=stderr)
            return real(root, *args, **kwargs)

        git_history._git = counting
        self.addCleanup(setattr, git_history, "_git", real)
        return fetches

    def test_parallel_history_tests_all_pass_with_exactly_one_fetch(self) -> None:
        fetches = self.count_fetches()
        start = threading.Barrier(THREADS)
        results: list[object] = [None] * THREADS

        def need(i: int) -> None:
            start.wait()
            try:
                results[i] = git_history.missing_history(self.clone, [self.b], depth=2)
            except Exception as exc:  # noqa: BLE001 - the thread's error is the test's finding
                results[i] = exc

        threads = [threading.Thread(target=need, args=(i,)) for i in range(THREADS)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(120)
        self.assertEqual(results, [None] * THREADS, "every parallel history test finds its commits")
        self.assertEqual(len(fetches), 1, f"one fetch for {THREADS} parallel callers, not {fetches}")
        self.assertTrue(git_history.has_commit(self.clone, self.b, depth=2))
        self.assertTrue(git_history.has_commit(self.clone, self.a))

    def test_a_git_lock_held_by_another_process_is_retried_not_needs_history(self) -> None:
        self.hold_shallow_lock(0.7)
        self.assertIsNone(git_history.missing_history(self.clone, [self.b], depth=2))

    def hold_shallow_lock(self, seconds: float | None) -> None:
        shallow_lock = Path(_git(self.clone, "rev-parse", "--path-format=absolute", "--git-dir")) / "shallow.lock"
        shallow_lock.write_text("")  # what another `git fetch` into this clone holds while it runs
        self.addCleanup(shallow_lock.unlink, missing_ok=True)
        now = [0.0]

        def sleep(pause: float) -> None:
            now[0] += pause
            if seconds is not None and now[0] >= seconds:
                shallow_lock.unlink(missing_ok=True)

        clock = types.SimpleNamespace(monotonic=lambda: now[0], sleep=sleep)
        patch = unittest.mock.patch.object(git_history, "time", clock)
        patch.start()
        self.addCleanup(patch.stop)

    def test_a_git_lock_held_past_four_quick_retries_is_still_waited_out(self) -> None:
        # cmux#41434 review: four retries (3 s in all) and a slow concurrent fetch came back as "needs history".
        self.hold_shallow_lock(4.5)
        self.assertIsNone(git_history.missing_history(self.clone, [self.b], depth=2))

    def test_a_git_lock_that_never_frees_is_lock_contention_not_needs_history(self) -> None:
        self.hold_shallow_lock(None)
        patch = unittest.mock.patch.object(git_history, "GIT_LOCK_WAIT_SECONDS", 1, create=True)
        patch.start()
        self.addCleanup(patch.stop)
        reason = git_history.missing_history(self.clone, [self.b], depth=2)
        self.assertIsNotNone(reason)
        self.assertTrue(reason.startswith("git lock held: "), reason)
        self.assertNotIn("needs history", reason)

    def test_a_commit_origin_lacks_is_still_needs_history(self) -> None:
        reason = git_history.missing_history(self.clone, ["0" * 40], depth=1)
        self.assertIsNotNone(reason)
        self.assertTrue(reason.startswith("needs history: " + "0" * 40), reason)

    def test_require_history_fails_on_ci_and_skips_elsewhere(self) -> None:
        for ci, outcome in (("true", AssertionError), ("", unittest.SkipTest)):
            with self.subTest(CI=ci):
                old = os.environ.get("CI")
                os.environ["CI"] = ci
                try:
                    with self.assertRaisesRegex(outcome, "^needs history: "):
                        git_history.require_history(self.clone, ["0" * 40])
                finally:
                    if old is None:
                        os.environ.pop("CI", None)
                    else:
                        os.environ["CI"] = old


    def short_lock_budget(self, seconds: float = 3) -> None:
        # The retry budget knob: a row that must fail fast shows a slip in seconds, not GIT_LOCK_WAIT_SECONDS.
        patch = unittest.mock.patch.object(git_history, "GIT_LOCK_WAIT_SECONDS", seconds, create=True)
        patch.start()
        self.addCleanup(patch.stop)

    def no_lock_retry_sleep(self) -> list[float]:
        """git_history's sleeps; the first fails the test, so a fast failure shows as a pause taken, not a time."""
        pauses: list[float] = []

        def sleep(seconds: float) -> None:
            pauses.append(seconds)
            raise AssertionError(f"slept {seconds}s: the error was waited out as a git lock")

        clock = types.SimpleNamespace(monotonic=time.monotonic, sleep=sleep)
        patch = unittest.mock.patch.object(git_history, "time", clock)
        patch.start()
        self.addCleanup(patch.stop)
        return pauses

    def test_a_permission_denied_lock_file_fails_fast_with_its_own_error(self) -> None:
        # cmux#41716 review F1: "Unable to create" and ".lock" are in git's line here too, but nothing holds the lock.
        git_dir = Path(_git(self.clone, "rev-parse", "--path-format=absolute", "--git-dir"))
        if os.geteuid() == 0:
            # root writes a read-only directory: git's words for it, as a non-root CI runner printed them.
            fetches = self.count_fetches(f"fatal: Unable to create '{git_dir}/shallow.lock': Permission denied")
        else:
            (git_dir / git_history.LOCK_FILE).touch()  # the history fetch's own flock file, made before the dir locks
            mode = git_dir.stat().st_mode
            git_dir.chmod(mode & ~0o222)  # git cannot create shallow.lock: Permission denied
            self.addCleanup(git_dir.chmod, mode)
            fetches = self.count_fetches()
        self.short_lock_budget()
        pauses = self.no_lock_retry_sleep()
        reason = git_history.missing_history(self.clone, [self.b], depth=2)
        self.assertIsNotNone(reason)
        self.assertTrue(reason.startswith("needs history: "), reason)
        self.assertIn("Permission denied", reason)
        self.assertNotIn("git lock held", reason)
        self.assertEqual(len(fetches), 1, f"one fetch, no lock retries: {fetches}")
        self.assertEqual(pauses, [], "a permission failure is not waited out as a lock")

    def test_a_remote_url_with_lock_in_it_fails_fast_with_its_own_error(self) -> None:
        # cmux#41716 review F1: real git, an origin whose path ends in ".lock" and does not exist.
        gone = Path(_git(self.clone, "rev-parse", "--path-format=absolute", "--git-dir")).parent.parent / "gone" / "repo.lock"
        _git(self.clone, "remote", "set-url", "origin", f"file://{gone}")
        self.short_lock_budget()
        fetches = self.count_fetches()
        pauses = self.no_lock_retry_sleep()
        reason = git_history.missing_history(self.clone, [self.b], depth=2)
        self.assertIsNotNone(reason)
        self.assertTrue(reason.startswith("needs history: "), reason)
        self.assertIn("repo.lock", reason)
        self.assertNotIn("git lock held", reason)
        self.assertEqual(len(fetches), 1, f"one fetch, no lock retries: {fetches}")
        self.assertEqual(pauses, [], "a bad remote URL is not waited out as a lock")

    def test_git_lock_line_is_retried_on_the_clock_until_the_budget(self) -> None:
        # The other side of the two rows above, on the same fake: git's own lock line is waited out, pause by pause.
        git_dir = Path(_git(self.clone, "rev-parse", "--path-format=absolute", "--git-dir"))
        fetches = self.count_fetches(f"fatal: Unable to create '{git_dir}/shallow.lock': File exists.\n\n"
                                     "Another git process seems to be running in this repository")
        self.short_lock_budget(3)
        now = [0.0]
        pauses: list[float] = []

        def sleep(seconds: float) -> None:
            pauses.append(seconds)
            now[0] += seconds

        clock = types.SimpleNamespace(monotonic=lambda: now[0], sleep=sleep)
        patch = unittest.mock.patch.object(git_history, "time", clock)
        patch.start()
        self.addCleanup(patch.stop)
        reason = git_history.missing_history(self.clone, [self.b], depth=2)
        self.assertIsNotNone(reason)
        self.assertTrue(reason.startswith("git lock held: "), reason)
        self.assertEqual(pauses, [0.5, 1.0], "backs off 0.5 s then 1 s; the next 2 s pause would pass the 3 s budget")
        self.assertEqual(len(fetches), 3, f"a fetch before each pause and one after the last: {fetches}")


class GitLockLine(unittest.TestCase):
    """git_history.git_lock_held: the lock path for git's own lock line, None for every other error."""

    def test_git_lock_line_is_a_held_lock(self) -> None:
        # As git 2.55 printed it on the CI runner for a stale shallow.lock (lockfile.c, unable_to_lock_message).
        held = ("fatal: Unable to create '/w/repo/.git/shallow.lock': File exists.\n\n"
                "Another git process seems to be running in this repository, or the lock file may be stale")
        self.assertEqual(git_history.git_lock_held(held), "/w/repo/.git/shallow.lock")
        self.assertEqual(git_history.git_lock_held(held.replace("fatal:", "error:", 1)), "/w/repo/.git/shallow.lock")

    def test_other_errors_are_not_a_held_lock(self) -> None:
        for stderr in (
            "fatal: Unable to create '/w/repo/.git/shallow.lock': Permission denied",
            "fatal: Unable to create '/w/repo/.git/shallow.lock': Read-only file system",
            "fatal: '/tmp/gone/repo.lock' does not appear to be a git repository\n"
            "fatal: Could not read from remote repository.",
            "fatal: unable to access 'https://example.invalid/team/repo.lock/': Could not resolve host",
            "fatal: Unable to create temporary file '/w/repo/.git/objects/pack/tmp_pack_XXXX': No space left on device",
            "error: some note naming another git process",
            "",
        ):
            with self.subTest(stderr=stderr):
                self.assertIsNone(git_history.git_lock_held(stderr))


# A retry condition that takes an error for a git lock by a substring of it. One of these lines in scripts/ or
# tests/ is the class cmux#41716 review F1 found: match git's whole lock line through git_history.git_lock_held.
# A string that is git's words or a git lock's name: ".lock", "index.lock", ".git/shallow.lock" (not "no gui.lock hold").
_LOCK_WORD = (r"(?:[^\"'\n]*(?:Unable to create|another git process)[^\"'\n]*"
              r"|(?:[^\"'\s]*/)?(?:shallow|index|HEAD|packed-refs|config|FETCH_HEAD|ORIG_HEAD)?\.lock)")
# A quoted file suffix or name (".json", "Package.swift"), and a comma-separated run of them.
_NAME = r"\s*[\"'][\w.-]*\.[\w.-]*[\"']"
_NAMES = r"(?:" + _NAME + r"\s*,)*" + _NAME
SUBSTRING_LOCK_MATCH = (
    # "x.lock" in err / "Unable to create" in stderr
    re.compile(r"[\"']" + _LOCK_WORD + r"[\"']\s+(?:not\s+)?in\s+[\w.()\[\]]*(?:err|stderr|out|output|text|msg|message)\b"),
    # LOCK_WORDS = (".lock", "Unable to create", ...), a word list a retry tests `any(word in err ...)` against;
    # not a list of file suffixes or names alone, one of them free of "lock" (FOLDER_DATA = (".json", ..., ".lock"),
    # scripts/ci/tooling_steps.py, #56807: base run 46008833629)
    re.compile(r"^\s*[A-Z][A-Z0-9_]*\s*(?::[^=]+)?=\s*[(\[{]"
               r"(?!(?=" + _NAMES + r"\s*,?\s*[)\]}]\s*(?:#.*)?$)(?=(?:" + _NAME + r"\s*,)*\s*[\"'](?![^\"']*lock)))"
               r".*[\"'](?:\.lock|Unable to create|another git process)[\"']"),
    # grep -q 'index.lock' / grep -qi "unable to create" on a captured error; not a file-name filter anchored
    # at the line's end (grep -qE '(^|/)Cargo\.lock$' on a list of changed paths): git's lock error never ends
    # in ".lock" (scripts/cmux-next/base-autofix-push.sh; base run 46770744508)
    re.compile(r"\bgrep\s+(?:-\w+\s+)*[\"']?[^\s\"']*(?:\\?\.lock\b(?!\$)|[Uu]nable to create|another git process)"),
)
SCANNED = ("scripts", "tests")
SKIPPED_DIRS = {"node_modules", "_vendor", ".git", "__pycache__"}


def substring_lock_matches(text: str) -> list[int]:
    """1-based numbers of the lines in `text` that take an error for a git lock by a substring."""
    if ".lock" not in text and "nable to create" not in text and "another git process" not in text:
        return []
    return [n for n, line in enumerate(text.splitlines(), 1) if any(p.search(line) for p in SUBSTRING_LOCK_MATCH)]


class NoSubstringLockRetry(unittest.TestCase):
    """The lint row: no retry under scripts/ or tests/ matches git's lock error by a ".lock" substring."""

    def test_the_detector_finds_each_shape_and_passes_the_exact_match(self) -> None:
        bad = (
            'GIT_LOCK_WORDS = (".lock", "Unable to create", "another git process")',
            'LOCK_FILES = (".lock", "index.lock")',
            'LOCK_HINTS = (".json", "another git process")',
            '        if ".lock" in err:',
            '    if "Unable to create" in result.stderr:',
            '    while "index.lock" in proc.stderr:',
            '    if ".git/shallow.lock" not in output:',
            'if grep -q "index.lock" "$err"; then',
            "grep -qi 'unable to create' \"$log\" && sleep 1",
        )
        for line in bad:
            with self.subTest(line=line):
                self.assertEqual(substring_lock_matches(line), [1])
        good = (
            "        if git_history.git_lock_held(err) is None:",
            '    lock_path = stem + ".lock"',
            '        hits += [f for f in files if f.endswith((".lock", ".sock"))]',
            '        for name in ("shallow.lock", "index.lock", "HEAD.lock"):',
            '    (partial / ".git/index.lock").write_text("")',
            'touch "$tmp/mac/.git/index.lock"',
            '    FOLDER_DATA = (".json", ".toml", ".txt", ".md", ".zon", "Package.swift", ".plist", ".lock", ".csv")',
            '    check("refuses with no gui.lock hold", rc == 2 and "no gui.lock hold" in err, err)',
            "    if grep -qE '(^|/)Cargo\\.lock$' <<<\"$held\"; then",
            "        held=\"$(grep -vE '(^|/)Cargo\\.lock$' <<<\"$held\" | sed '/^$/d' || true)\"",
        )
        for line in good:
            with self.subTest(line=line):
                self.assertEqual(substring_lock_matches(line), [])

    def test_no_script_or_test_retries_on_a_lock_substring(self) -> None:
        found: list[str] = []
        for top in SCANNED:
            for folder, dirs, files in os.walk(REPO / top):
                dirs[:] = [d for d in dirs if d not in SKIPPED_DIRS]
                for name in files:
                    if not name.endswith((".py", ".sh", ".bash")):
                        continue
                    path = Path(folder) / name
                    if path == Path(__file__).resolve():
                        continue  # the detector's own rows
                    try:
                        text = path.read_text(encoding="utf-8")
                    except (UnicodeDecodeError, OSError):
                        continue
                    found += [f"{path.relative_to(REPO)}:{n}" for n in substring_lock_matches(text)]
        self.assertEqual(found, [], "match git's whole lock line with git_history.git_lock_held, not a substring")


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=(), serial_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    _ensure_shallow_template()
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_GIT_HISTORY_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('ShallowClone', 'NoSubstringLockRetry'), ()))
    unittest.main()
