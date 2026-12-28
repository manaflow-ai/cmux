#!/usr/bin/env python3
"""The pre-push hook refuses a feat-cmux-next push that changes a scheduled workflow main runs differently, or adds an
unbounded job (no timeout-minutes, or an always() that queues on a cancelled run).

The production journey's schedule registers from main, so main's copy of .github/workflows/cloud-journey-prod.yml is
what runs; only the scripts come from feat-cmux-next. cmux#43781 (2026-11-15) added --preclaim-login to
feat-cmux-next's copy only, and production never ran it until cmux#43866 brought main's copy along.

Each test uses the fixture of tests/test_cmux_next_prepush_gate.py (the real hook installer and the real
scripts/cmux-next checks in a throwaway repository, pushed through `git push` to a bare origin). Manual lane (kept out
of CI under Lawrence's 2026-10-23 no-new-CI rule, since lifted); hq's NOW names a standing difference between the
two copies.
"""
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): it drops inherited
# GIT_DIR / GIT_INDEX_FILE / GIT_CONFIG redirects and turns off git's background maintenance in temp repos.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
import atexit
import importlib.util
import multiprocessing
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path


def _load_gate_tests():
    """tests/test_cmux_next_prepush_gate.py by name, its folder put on sys.path so `python3 -I` runs this file too:
    a path load made a second module object for the file the other prepush test loads (test_script_module_loads)."""
    folder = str(Path(__file__).resolve().parent)
    if folder not in sys.path:
        sys.path.insert(0, folder)
    return importlib.import_module("test_cmux_next_prepush_gate")


gate_tests = _load_gate_tests()
# Not bound to a module name: unittest would collect PrePushGateTests here too and run its whole suite.
_fixture = gate_tests.PrePushGateTests.__dict__

WORKFLOW = ".github/workflows/cloud-journey-prod.yml"
JOURNEY = """name: Cloud journey (production)
on:
  workflow_dispatch:
jobs:
  journey:
    runs-on: ubuntu-latest
{environment}
    steps:
      # Run the journey.
      - run: bun scripts/cmux-next/cloud-journey.ts --backend prod{flags}
"""
# feat-cmux-next's environment form and main's: one setting, never a difference on their own.
FEAT_ENV = "    environment:\n      name: cmux-next-cloud-journey\n      deployment: false"
MAIN_ENV = "    environment: cmux-next-cloud-journey"
FEAT = JOURNEY.format(environment=FEAT_ENV, flags="")
MAIN = JOURNEY.format(environment=MAIN_ENV, flags="")
FEAT_NEW_FLAG = JOURNEY.format(environment=FEAT_ENV, flags=" --preclaim-login cmux-tui")
FEAT_COMMENT = FEAT.replace("# Run the journey.", "# Run the production journey.")
SCHEDULED = ".github/workflows/sweep.yml"
SWEEP = """name: sweep
on:
  schedule:
    - cron: "{cron}"
  workflow_dispatch:
jobs:
  sweep:
    runs-on: ubuntu-latest
    timeout-minutes: {timeout}
    steps:
      - run: echo sweep
"""
NIGHTLY = ".github/workflows/nightly.yml"
NIGHTLY_YML = """name: Nightly macOS build
on:
  push:
    branches: [main]
  schedule:
    - cron: "{cron}"
  workflow_dispatch:
jobs:
  decide:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - run: echo decide
  {job}:
    needs: decide
    runs-on: ubuntu-latest
    timeout-minutes: 60
    steps:
      - uses: actions/setup-node@48b55a011bda9f5d6aeb4c2d9c7362e8dae4041e
        with:
          node-version: {node}
"""
UNSCHEDULED = ".github/workflows/check.yml"
PLAIN = """name: check
on:
  push:
jobs:
  check:
    runs-on: ubuntu-latest
{bound}    steps:
      - run: echo check
"""
TAIL = """  report:
    needs: check
    if: {cond}
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - run: echo report
"""


_TWINS_BASE: list[tuple[Path, str, str, int]] = []


def _cleanup_twins_base() -> None:
    pid = os.getpid()
    for base_dir, _, _, creator_pid in list(_TWINS_BASE):
        if creator_pid == pid:
            shutil.rmtree(base_dir, ignore_errors=True)


atexit.register(_cleanup_twins_base)


def _fast_copy(source, destination):
    """Hardlink immutable script/object files; clone-copy small mutable metadata."""
    s = str(source)
    if (
        "/objects/" in s
        or "/scripts/" in s
        or ("/cmux-git-hooks/" in s and not s.endswith(("/install.lock", "/.in-use")))
    ):
        try:
            os.link(source, destination)
            return destination
        except OSError:
            pass
    return gate_tests.clone_copy(source, destination)


class MainTwinPushTests(unittest.TestCase):
    _gate_setUp = _fixture["setUp"]
    copy_sources = _fixture["copy_sources"]
    git = _fixture["git"]
    write = _fixture["write"]
    commit = _fixture["commit"]
    push = _fixture["push"]
    push_ref = _fixture["push_ref"]
    remote_head = _fixture["remote_head"]

    def _build_twins(self, feat=FEAT, main=MAIN):
        self.write(WORKFLOW, feat)
        self.commit("feat-cmux-next's journey workflow")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("checkout", "--quiet", "-b", "main")
        self.write(WORKFLOW, main)
        self.commit("main's journey workflow")
        self.assertEqual(self.push_ref("main", "--no-verify").returncode, 0)
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")

    def setUp(self):
        if not _TWINS_BASE or not _TWINS_BASE[0][0].is_dir():
            self._gate_setUp()
            self.env["CMUX_PREPUSH_QUEUE_DIR"] = str(self.root)
            self._build_twins(FEAT, MAIN)
            base_dir = Path(tempfile.mkdtemp(prefix="cmux-prepush-twins-base-"))
            for name in (self.repo.name, self.origin.name):
                shutil.copytree(self.root / name, base_dir / name, symlinks=True, copy_function=gate_tests.clone_copy)
            _TWINS_BASE[:] = [(base_dir, str(self.root), str(self.root.resolve()), os.getpid())]
            self._has_default_twins = True
            return
        self.temporary = tempfile.TemporaryDirectory(prefix="cmux-prepush-gate-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.repo = self.root / "repository"
        self.origin = self.root / "origin.git"
        self.global_config = self.root / "gitconfig"
        self.global_config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n"
                                      + git_fixture_env.CONFIG_FILE_OPT_OUT)
        self.env = {key: value for key, value in os.environ.items()
                    if not key.startswith("GIT_") and key not in gate_tests.AGENT_VARS}
        self.env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(self.global_config),
                        HOME=str(self.root), CMUX_LINT_TOOLS_DIR=str(gate_tests.TOOLS),
                        CMUX_PREPUSH_CPU_BUSY_FOR_TEST="0",
                        CMUX_PREPUSH_QUEUE_DIR=str(self.root))
        git_fixture_env.without_auto_maintenance(self.env)
        base_dir, old_raw, old_real, _ = _TWINS_BASE[0]
        for name in (self.repo.name, self.origin.name):
            shutil.copytree(base_dir / name, self.root / name, symlinks=True, copy_function=_fast_copy)
        gate_tests._relocate_git_metadata(self.repo, old_raw, old_real, self.root)
        self._has_default_twins = True

    def base_with_twins(self, feat=FEAT, main=MAIN):
        """origin/feat-cmux-next and origin/main each carry their copy of the journey workflow."""
        if feat == FEAT and main == MAIN and getattr(self, "_has_default_twins", False):
            return
        base = gate_tests._BASE_FIXTURES.get(type(self).copy_sources)
        if base is not None and base[0].is_dir():
            shutil.rmtree(self.repo, ignore_errors=True)
            shutil.rmtree(self.origin, ignore_errors=True)
            base_dir, old_raw, old_real, _ = base
            for name in (self.repo.name, self.origin.name):
                shutil.copytree(base_dir / name, self.root / name, symlinks=True, copy_function=_fast_copy)
            gate_tests._relocate_git_metadata(self.repo, old_raw, old_real, self.root)
        else:
            self._gate_setUp()
            self.env["CMUX_PREPUSH_QUEUE_DIR"] = str(self.root)
        self._has_default_twins = False
        self._build_twins(feat=feat, main=main)

    def test_a_job_change_main_lacks_is_refused_and_names_the_twin_pr_to_open(self):
        self.base_with_twins()
        before = self.remote_head()
        self.write(WORKFLOW, FEAT_NEW_FLAG)
        self.commit("journey: copy the login on spare.ready")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before, "a change production never runs must not reach origin")
        self.assertIn("Scheduled workflows match main's", output)
        self.assertIn("gh pr create --base main", output)
        self.assertIn("Main-Twin:", output)

    def test_a_main_twin_trailer_lets_the_change_through(self):
        self.base_with_twins()
        self.write(WORKFLOW, FEAT_NEW_FLAG)
        self.commit("journey: copy the login on spare.ready\n\nMain-Twin: https://github.com/manaflow-ai/cmux/pull/1")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_comment_only_change_passes(self):
        self.base_with_twins()
        self.write(WORKFLOW, FEAT_COMMENT)
        self.commit("journey: a clearer comment")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_runner_only_change_passes(self):
        # main pins the secret-holding job to a literal label; feat-cmux-next runs it from the pool (cmux#43866).
        self.base_with_twins()
        self.write(WORKFLOW, FEAT.replace("runs-on: ubuntu-latest", "runs-on: ${{ fromJSON(vars.RUNNER_POOLS).linux_8 }}"))
        self.commit("journey: run from the pool")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_change_that_brings_feat_back_to_main_passes(self):
        # feat-cmux-next had drifted (the flag main lacked); a push that undoes it matches main and needs no twin.
        self.base_with_twins(feat=FEAT_NEW_FLAG)
        self.write(WORKFLOW, FEAT)
        self.commit("journey: match main again")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_change_main_already_has_passes(self):
        # The twin landed on main first: feat-cmux-next's push makes the two copies' jobs match.
        self.base_with_twins(main=JOURNEY.format(environment=MAIN_ENV, flags=" --preclaim-login cmux-tui"))
        self.write(WORKFLOW, FEAT_NEW_FLAG)
        self.commit("journey: copy the login on spare.ready (main has it)")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # Every scheduled workflow, not only the journey (cmuxterm-hq boneheaded-designs section 10: thirteen scheduled
    # files existed only on feat-cmux-next and never fired).

    def test_a_scheduled_workflow_main_lacks_is_refused(self):
        self.base_with_twins()
        before = self.remote_head()
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("sweep: run the large seed window daily")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("Scheduled workflows match main's", output)
        self.assertIn("never fires", output)

    def old_scheduled_file_main_lacks(self) -> str:
        """origin/feat-cmux-next already has sweep.yml with its schedule, and main has no copy: base's drift."""
        self.base_with_twins()
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("sweep: an old scheduled file main never got")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        return self.remote_head()

    def test_a_step_edit_in_a_scheduled_file_main_already_lacked_warns_and_passes(self):
        # The missing twin is base's, not the push's: a push that edits only a step (no job, no cron) did not cause
        # it, so it is warned about and goes through. Before, any edit to the file was refused for main's missing copy.
        self.old_scheduled_file_main_lacks()
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30").replace("echo sweep", "echo sweep twice"))
        self.commit("sweep: say it twice")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())
        self.assertIn("WARNING", output)
        self.assertIn("sweep.yml", output)
        self.assertIn("before this push", output)

    def test_a_cron_edit_in_a_scheduled_file_main_lacks_is_still_refused(self):
        # The push's own change to the schedule of a file main has no copy of: still refused.
        before = self.old_scheduled_file_main_lacks()
        self.write(SCHEDULED, SWEEP.format(cron="5 3 * * *", timeout="30"))
        self.commit("sweep: run earlier")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("never fires", output)

    def test_a_scheduled_workflow_with_its_twin_named_passes(self):
        self.base_with_twins()
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("sweep: run the large seed window daily\n\nMain-Twin: https://github.com/manaflow-ai/cmux/pull/1")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_cron_change_main_lacks_is_refused(self):
        self.base_with_twins()
        self.git("checkout", "--quiet", "main")
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("main's sweep")
        self.assertEqual(self.push_ref("main", "--no-verify").returncode, 0)
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("feat-cmux-next's sweep, the same as main's\n\nMain-Twin: https://github.com/manaflow-ai/cmux/pull/1")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(SCHEDULED, SWEEP.format(cron="17 */6 * * *", timeout="30"))
        self.commit("sweep: every six hours")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("jobs or crons now differ", output)

    # A path whose main copy is another workflow: classic's nightly.yml beside NEXT's (cmux#44131). Its jobs never
    # match main's, so no twin of a job change can exist; only its crons are held.

    def base_with_other_workflows(self):
        """origin/main's nightly.yml is classic's build and feat-cmux-next's is NEXT's: one path, other job names."""
        self.base_with_twins()
        self.git("checkout", "--quiet", "main")
        self.write(NIGHTLY, NIGHTLY_YML.format(cron="17 */6 * * *", job="build-classic", node='"20"'))
        self.commit("main's nightly: classic's build")
        self.assertEqual(self.push_ref("main", "--no-verify").returncode, 0)
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.write(NIGHTLY, NIGHTLY_YML.format(cron="17 */6 * * *", job="build-next", node='"24.22.1"'))
        self.commit("feat-cmux-next's nightly: NEXT's build")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")

    def test_a_job_change_in_a_file_main_runs_as_another_workflow_passes(self):
        # cmux#44131's case: setup-node reads .node-version in NEXT's nightly.yml; main's nightly.yml is classic's,
        # whose only Node pin is "20" and whose jobs have other names, so there is no twin PR to open.
        self.base_with_other_workflows()
        self.write(NIGHTLY, NIGHTLY_YML.format(cron="17 */6 * * *", job="build-next", node="${{ needs.decide.outputs.node_version }}"))
        self.commit("ci: every setup-node step reads its Node version from one file")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_cron_change_in_a_file_main_runs_as_another_workflow_is_refused(self):
        self.base_with_other_workflows()
        before = self.remote_head()
        self.write(NIGHTLY, NIGHTLY_YML.format(cron="47 8 * * *", job="build-next", node='"24.22.1"'))
        self.commit("nightly: once a day")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("another workflow under this path", output)

    def test_a_job_added_to_a_file_that_matched_main_is_refused(self):
        # Matching job names before the push make main's copy the same workflow: a new job there needs its twin.
        self.base_with_twins()
        self.git("checkout", "--quiet", "main")
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("main's sweep")
        self.assertEqual(self.push_ref("main", "--no-verify").returncode, 0)
        self.git("checkout", "--quiet", "feat-cmux-next")
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30"))
        self.commit("feat-cmux-next's sweep, the same as main's\n\nMain-Twin: https://github.com/manaflow-ai/cmux/pull/1")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head()
        self.write(SCHEDULED, SWEEP.format(cron="17 7 * * *", timeout="30")
                   + "  sweep-more:\n    runs-on: ubuntu-latest\n    timeout-minutes: 30\n    steps:\n      - run: echo more\n")
        self.commit("sweep: a second pass")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("jobs or crons now differ", output)

    def test_a_branch_cut_from_main_adding_its_scheduled_file_passes(self):
        # The main twin PR itself (cmux#48672, 2026-11-21): a branch off main that adds a scheduled shim is main's
        # copy, the one that fires, so it needs no trailer naming a twin.
        self.base_with_twins()
        self.git("checkout", "--quiet", "-b", "lane/main-shim", "origin/main")
        self.write(SCHEDULED, SWEEP.format(cron="11,41 * * * *", timeout="5"))
        self.commit("sweep: a scheduled shim on main")

        result = self.push_ref("HEAD:refs/heads/lane/main-shim")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("lane/main-shim", result.stdout + result.stderr)

    # Every job is bounded (boneheaded-designs section 11).

    def test_a_job_with_no_timeout_is_refused(self):
        self.base_with_twins()
        before = self.remote_head()
        self.write(UNSCHEDULED, PLAIN.format(bound=""))
        self.commit("a check with no bound")

        result = self.push()

        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head(), before)
        self.assertIn("Workflow jobs are bounded", output)
        self.assertIn("check.yml:check: no timeout-minutes", output)

    def test_an_always_tail_job_is_refused_and_not_cancelled_passes(self):
        self.base_with_twins()
        self.write(UNSCHEDULED, PLAIN.format(bound="    timeout-minutes: 5\n") + TAIL.format(cond="always()"))
        self.commit("a report after the check")

        refused = self.push()

        output = refused.stdout + refused.stderr
        self.assertNotEqual(refused.returncode, 0, output)
        self.assertIn("check.yml:report: if: always() still queues on a cancelled run", output)
        self.write(UNSCHEDULED, PLAIN.format(bound="    timeout-minutes: 5\n") + TAIL.format(cond="${{ !cancelled() }}"))
        self.commit("the report skips on a cancelled run")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)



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


def _run_parallel_main(priority_classes=()):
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
    prio = set(priority_classes)
    method_prio = {
        "test_an_always_tail_job_is_refused_and_not_cancelled_passes": 0,
        "test_a_step_edit_in_a_scheduled_file_main_already_lacked_warns_and_passes": 1,
        "test_a_branch_cut_from_main_adding_its_scheduled_file_passes": 2,
        "test_a_job_with_no_timeout_is_refused": 3,
        "test_a_change_main_already_has_passes": 4,
        "test_a_runner_only_change_passes": 5,
    }
    work.sort(key=lambda item: (0 if item[0] in prio else 1, method_prio.get(item[1], 99), item[0], item[1]))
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

    # Pre-warm gate_tests._BASE_FIXTURES once in the parent so fork workers reuse it via COW and
    # parent atexit cleans it up (fork workers exit via os._exit() and would otherwise leak copies).
    warm = MainTwinPushTests(work[0][1])
    warm.setUp()
    try:
        warm.tearDown()
    finally:
        warm.doCleanups()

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
        and os.environ.get("TEST_CMUX_NEXT_PREPUSH_MAIN_TWIN_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(()))
    unittest.main()
