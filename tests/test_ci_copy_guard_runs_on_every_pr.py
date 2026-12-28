#!/usr/bin/env python3
"""The CI copy guard runs on every pull request that touches the copy, on the cheap tier too.

cmux#77612 added scripts/ci/overflow_memory_floor.py by hand. The guard that refuses that
(ci/steps.d/ci-copy-of-cmux-infra.toml) was only a land_gate step of pr-pipeline.yml's linux job, which the router
starts only on the full tier, so its cheap-tier run judged nothing and the head merged with the guard's red unread.
scripts/ci/fast_gate_static_checks.py (the fast gates' "static checks (changed inputs)" job, started on every pull
request whose change selects a guard) now carries the guard, routed by the step's own inputs.
"""
from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import fast_gate_static_checks as mod  # noqa: E402
import multiprocessing
import os
import threading
import time

# cmux#77612's changed files (head e31b351be40c797a875f269ddabe0d852f23a357).
PR_77612 = [
    ".github/workflows/agent-pane-acpmux-cache.yml",
    ".github/workflows/app-ffi-release.yml",
    ".github/workflows/cas-replay.yml",
    ".github/workflows/cmux-next-base-autofix.yml",
    ".github/workflows/cmux-next-fast-gates.yml",
    ".github/workflows/cmux-next-react-doctor.yml",
    ".github/workflows/cmux-tui.yml",
    ".github/workflows/nightly-interaction-latency.yml",
    ".github/workflows/web-bundle-matrix.yml",
    "ci/steps.d/overflow-memory-floor.toml",
    "scripts/ci/overflow_memory_floor.py",
]


def guard() -> tuple:
    return next(g for g in mod.GUARDS if g[0] == mod.COPY_GUARD)


class CopyGuardRoutes(unittest.TestCase):
    def test_77612_new_scripts_ci_file_routes_the_copy_guard(self):
        self.assertIn(mod.COPY_GUARD, [g[0] for g in mod.selected(PR_77612)])
        with tempfile.TemporaryDirectory() as tmp:
            changed = Path(tmp) / "changed.txt"
            changed.write_text("\n".join(PR_77612) + "\n")
            out = subprocess.check_output(
                ["python3", "-I", str(ROOT / "scripts/ci/fast_gate_static_checks.py"), "--route", "--changed",
                 str(changed)], text=True, stdin=subprocess.DEVNULL, timeout=300)
        self.assertEqual(out.strip(), "true")

    def test_every_copy_path_routes_it(self):
        # cmux#77627 hand-edited scripts/ci/one_linux_label.py. No pin path: RFD 0284 step 3 (cmux#79951) deletes
        # cmux's pin and its route, and this test reaches cmux's checkout through the ci-stable overlay.
        for path in ("scripts/ci/one_linux_label.py", "scripts/ci/nested/new.sh", "tests/test_anything.py",
                     ".github/ci-infra.manifest"):
            self.assertIn(mod.COPY_GUARD, [g[0] for g in mod.selected([path])], path)
        for path in ("docs/x.md", "Packages/macOS/CmuxNext/Sources/A.swift", "tests/fixtures/x.json"):
            self.assertNotIn(mod.COPY_GUARD, [g[0] for g in mod.selected([path])], path)

    def test_inputs_are_the_steps_own(self):
        step_file = ROOT / mod.COPY_STEP_FILE
        if not step_file.is_file():
            self.skipTest(f"{mod.COPY_STEP_FILE} is cmux's; run against a cmux checkout (run_guards.py --cmux)")
        import tomllib
        inputs = tomllib.loads(step_file.read_text())["step"][mod.COPY_STEP]["inputs"]
        self.assertEqual(guard()[2], tuple(mod.glob_prefix(p) for p in inputs))

    def test_glob_prefix(self):
        self.assertEqual(mod.glob_prefix("scripts/ci/**"), "scripts/ci/")
        self.assertEqual(mod.glob_prefix("tests/test_*"), "tests/test_")
        self.assertEqual(mod.glob_prefix(".github/ci-infra.manifest"), ".github/ci-infra.manifest")


class CopyGuardJudges(unittest.TestCase):
    """The guard's command on a merge like #77612's is red and the pull request's; on its base, green."""

    def git(self, root: Path, *args: str) -> str:
        return subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@invalid",
                               "-c", "commit.gpgsign=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0",
                               *args], check=True, capture_output=True, text=True).stdout

    def test_77612_merge_is_red_and_its_base_green(self):
        test = ROOT / "tests/test_scripts_ci_moved_to_cmux_infra.py"
        if not test.is_file():
            self.skipTest("the copy test is cmux's; run against a cmux checkout (run_guards.py --cmux)")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            (repo / "tests").mkdir(parents=True)
            (repo / "scripts/ci").mkdir(parents=True)
            (repo / ".github").mkdir()
            shutil.copy(test, repo / "tests" / test.name)
            (repo / "scripts/ci/listed.py").write_text("x = 1\n")
            import hashlib
            digest = hashlib.sha256(b"x = 1\n").hexdigest()
            (repo / ".github/ci-infra.manifest").write_text(f"# copy\n{digest}  scripts/ci/listed.py\n")
            git_fixture_env.init_repo(repo)
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-q", "-m", "base")
            self.git(repo, "commit", "-q", "--allow-empty", "-m", "base tip")
            base = self.git(repo, "rev-parse", "HEAD").strip()
            self.assertEqual(mod.run(guard()[1], repo)[0], 0)
            (repo / "scripts/ci/overflow_memory_floor.py").write_text("print('floor')\n")
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-q", "-m", "#77612")
            rc, out, _ = mod.run(guard()[1], repo)
            self.assertNotEqual(rc, 0, out)
            self.assertIn("scripts/ci/overflow_memory_floor.py", out)
            with tempfile.TemporaryDirectory() as base_tree:
                mod.export(repo, base, Path(base_tree))
                base_rc, base_out, _ = mod.run(guard()[1], Path(base_tree))
            self.assertEqual(base_rc, 0, base_out)
            self.assertEqual(mod.judge({mod.COPY_GUARD: (rc, out, 0.0)},
                                       {mod.COPY_GUARD: (base_rc, base_out, 0.0)}), [mod.COPY_GUARD])


class CopyGuardBaseOnAPullRequestHead(unittest.TestCase):
    """On the merge tree the guard's base is --base, not HEAD^1 (2026-12-11, cmux#78989, #79859, #79742).

    A controller placement checks out the pull request's head. When that head merged the base in, HEAD^1 is the lane,
    so the base's own pin bump and drift were charged to a pull request that never touched scripts/ci."""

    git = CopyGuardJudges.git

    def fixture(self, repo: Path) -> dict[str, str]:
        import hashlib
        (repo / "scripts/ci").mkdir(parents=True)
        (repo / ".github").mkdir()
        (repo / "scripts/ci/affected-jobs.json").write_text("{}\n")
        digest = hashlib.sha256(b"{}\n").hexdigest()
        (repo / ".github/ci-infra.manifest").write_text(f"# copy\n{digest}  scripts/ci/affected-jobs.json\n")
        (repo / ".github/ci-infra.pin").write_text("0" * 40 + "\n")
        git_fixture_env.init_repo(repo)
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", "fork point")
        fork = self.git(repo, "rev-parse", "HEAD").strip()
        # The base: a pin bump, then a hand edit of a pinned file (cmux#79422's drift).
        (repo / ".github/ci-infra.pin").write_text("1" * 40 + "\n")
        (repo / "scripts/ci/affected-jobs.json").write_text('{"edited": "by hand"}\n')
        self.git(repo, "commit", "-q", "-am", "base: pin bump and a hand edit")
        base = self.git(repo, "rev-parse", "HEAD").strip()
        # The lane forked before both and touches no copy path.
        self.git(repo, "checkout", "-q", "-b", "lane", fork)
        (repo / "README.md").write_text("lane\n")
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", "lane change")
        lane = self.git(repo, "rev-parse", "HEAD").strip()
        return {"fork": fork, "base": base, "lane": lane}

    def test_a_head_that_merged_the_base_in_is_judged_from_the_base(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            revs = self.fixture(repo)
            self.git(repo, "merge", "-q", "--no-ff", "--no-edit", revs["base"])  # HEAD^1 = lane, HEAD^2 = base
            self.assertEqual(self.git(repo, "rev-parse", "HEAD^1").strip(), revs["lane"])
            self.assertEqual(mod.copy_base(repo, revs["base"], "HEAD"), revs["base"])
            cmd = mod.on_merge(guard()[1], mod.copy_base(repo, revs["base"], "HEAD"))
            self.assertIn(f"CMUX_CI_COPY_BASE={revs['base']}", cmd)
            self.assertNotIn(mod.COPY_BASE_ENV, cmd)

    def test_githubs_merge_ref_keeps_head_1(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            revs = self.fixture(repo)
            self.git(repo, "checkout", "-q", "--detach", revs["base"])
            self.git(repo, "merge", "-q", "--no-ff", "--no-edit", revs["lane"])  # HEAD^1 = base, as on refs/pull/N/merge
            self.assertEqual(mod.copy_base(repo, revs["base"], "HEAD"), "HEAD^1")

    def test_a_tree_without_the_history_gets_the_base_itself(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            repo.mkdir()
            git_fixture_env.init_repo(repo)
            self.git(repo, "commit", "-q", "--allow-empty", "-m", "only")
            self.assertEqual(mod.copy_base(repo, "f" * 40, "HEAD"), "f" * 40)

    def test_the_base_tree_keeps_head_1(self):
        self.assertIn(mod.COPY_BASE_ENV, guard()[1])

    def test_the_copy_test_on_such_a_head_is_green_from_the_base_and_red_from_head_1(self):
        test = ROOT / "tests/test_scripts_ci_moved_to_cmux_infra.py"
        if not test.is_file():
            self.skipTest("the copy test is cmux's; run against a cmux checkout (run_guards.py --cmux)")
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            (repo / "tests").mkdir(parents=True)
            shutil.copy(test, repo / "tests" / test.name)
            revs = self.fixture(repo)
            self.git(repo, "merge", "-q", "--no-ff", "--no-edit", revs["base"])
            rc, out, _ = mod.run(mod.on_merge(guard()[1], mod.copy_base(repo, revs["base"], "HEAD")), repo)
            self.assertEqual(rc, 0, out)
            self.assertNotEqual(mod.run(guard()[1], repo)[0], 0, "HEAD^1 charges the base's drift to the lane")


class CopyGuardSkipsWhenAbsent(unittest.TestCase):
    """RFD 0284 step 3: cmux deletes the copy test; the guard passes with a note then, and still runs it when present."""

    def run_guard(self, root: Path) -> subprocess.CompletedProcess:
        argv = [a for a in guard()[1]]
        return subprocess.run(argv, cwd=root, capture_output=True, text=True)

    def test_absent_test_passes_with_a_note(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = self.run_guard(Path(tmp))
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            self.assertIn("absent", p.stdout)

    def test_present_test_runs_and_its_failure_is_red(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "tests").mkdir()
            (Path(tmp) / mod.COPY_TEST).write_text("import sys\nprint('ran-copy-test')\nsys.exit(3)\n")
            p = self.run_guard(Path(tmp))
            self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
            self.assertIn("ran-copy-test", p.stdout)
            (Path(tmp) / mod.COPY_TEST).write_text("print('ran-copy-test')\n")
            self.assertEqual(self.run_guard(Path(tmp)).returncode, 0)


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


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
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
                work.append((obj.__name__, method))
    work.sort()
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
        and os.environ.get('TEST_CI_COPY_GUARD_RUNS_ON_EVERY_PR_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
