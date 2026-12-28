#!/usr/bin/env python3
"""The pre-push hook refuses a push whose changed workflow does not parse as YAML.

dd8b867f (2026-11-06, a direct commit to feat-cmux-next) left an unquoted colon-space in a
workflow_dispatch input description of .github/workflows/nightly.yml. GitHub could not load the
workflow, so every push made a 0-job failed run of it and no nightly built for 3.5 hours.

Each test uses the fixture of tests/test_cmux_next_prepush_gate.py (the real hook installer and the
real scripts/cmux-next checks in a throwaway repository, pushed through `git push` to a bare origin),
so the installed trusted hook copy is what runs. Manual lane (kept out of CI under the 2026-10-23 no-new-CI rule, since lifted); CI's
"Lint every workflow" step (actionlint) is the pull request and push backstop.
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
import shutil
import sys
import os
import tempfile
import unittest
from pathlib import Path
import multiprocessing
import threading
import time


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

WORKFLOW = ".github/workflows/nightly.yml"
DESCRIPTION = ("nightly-next only. One diagnostic notary submission of a build with exactly this one "
               "browser-import part compiled out. Leave empty to ship the import exactly as it would ship: "
               "is Apple's status 7000 hold still there?")
NIGHTLY = """name: nightly
on:
  workflow_dispatch:
    inputs:
      notary_test_import_part:
        description: {description}
        required: false
        default: ""
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
"""
# dd8b867f's shape: a plain scalar with ": " inside it is a second mapping value on one line.
BROKEN = NIGHTLY.format(description=DESCRIPTION)
QUOTED = NIGHTLY.format(description=f'"{DESCRIPTION}"')
CHANGED = QUOTED.replace("echo ok", "echo still ok")


_WORKFLOW_BASE: list[tuple[Path, str, str, int]] = []


def _cleanup_workflow_base() -> None:
    pid = os.getpid()
    for base_dir, _, _, creator_pid in list(_WORKFLOW_BASE):
        if creator_pid == pid:
            shutil.rmtree(base_dir, ignore_errors=True)


atexit.register(_cleanup_workflow_base)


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


class WorkflowYamlPushTests(unittest.TestCase):
    _gate_setUp = _fixture["setUp"]
    copy_sources = _fixture["copy_sources"]
    git = _fixture["git"]
    write = _fixture["write"]
    commit = _fixture["commit"]
    push = _fixture["push"]
    push_ref = _fixture["push_ref"]
    remote_head = _fixture["remote_head"]
    remote_head_of = _fixture["remote_head_of"]

    def _build_workflow_base(self):
        self.write(WORKFLOW, QUOTED)
        self.commit("a nightly workflow that parses")
        self.git("push", "--quiet", "--no-verify", "origin", "feat-cmux-next")
        self.git("fetch", "--quiet", "origin")

    def setUp(self):
        if not _WORKFLOW_BASE or not _WORKFLOW_BASE[0][0].is_dir():
            self._gate_setUp()
            self.env["CMUX_PREPUSH_QUEUE_DIR"] = str(self.root)
            self._build_workflow_base()
            base_dir = Path(tempfile.mkdtemp(prefix="cmux-prepush-wfyaml-base-"))
            for name in (self.repo.name, self.origin.name):
                shutil.copytree(self.root / name, base_dir / name, symlinks=True, copy_function=gate_tests.clone_copy)
            _WORKFLOW_BASE[:] = [(base_dir, str(self.root), str(self.root.resolve()), os.getpid())]
            self._has_base_workflow = True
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
        base_dir, old_raw, old_real, _ = _WORKFLOW_BASE[0]
        for name in (self.repo.name, self.origin.name):
            shutil.copytree(base_dir / name, self.root / name, symlinks=True, copy_function=_fast_copy)
        gate_tests._relocate_git_metadata(self.repo, old_raw, old_real, self.root)
        self._has_base_workflow = True

    def base_with_workflow(self):
        """origin/feat-cmux-next carries a nightly.yml that parses."""
        if getattr(self, "_has_base_workflow", False):
            return
        self._build_workflow_base()

    def assert_refused(self, result, before, ref):
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertEqual(self.remote_head_of(ref), before, "the workflow that does not parse must not reach origin")
        self.assertIn("Workflow YAML parses", output)
        # File and line of the description (line 6 of the fixture), so the fix needs no search.
        self.assertIn(f"{WORKFLOW}:6:", output)

    def test_a_direct_push_to_feat_cmux_next_with_a_workflow_that_does_not_parse_is_refused_even_with_a_skip_reason(self):
        self.base_with_workflow()
        before = self.remote_head()
        self.write(WORKFLOW, BROKEN)
        self.commit("notary bisect input")

        result = self.push(CMUX_NEXT_CHECKS_SKIP_REASON="unrelated")

        self.assert_refused(result, before, "feat-cmux-next")
        self.assertIn("does not skip", result.stdout + result.stderr)

    def test_a_push_to_main_with_a_workflow_that_does_not_parse_is_refused(self):
        self.base_with_workflow()
        self.git("checkout", "--quiet", "-b", "main")
        first = self.push_ref("main", "--no-verify")
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.git("fetch", "--quiet", "origin")
        before = self.remote_head_of("main")
        self.write(WORKFLOW, BROKEN)
        self.commit("notary bisect input on main")

        result = self.push_ref("main")

        self.assert_refused(result, before, "main")

    def test_a_push_that_changes_a_workflow_that_still_parses_passes(self):
        self.base_with_workflow()
        self.write(WORKFLOW, CHANGED)
        self.commit("a workflow change that parses")

        result = self.push()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.remote_head(), self.git("rev-parse", "HEAD").stdout.strip())

    def test_a_later_commit_that_fixes_the_workflow_lets_the_push_through(self):
        # GitHub loads the pushed head's workflow: a broken middle commit fixed before the push is not refused.
        self.base_with_workflow()
        self.write(WORKFLOW, BROKEN)
        self.commit("broken")
        self.write(WORKFLOW, CHANGED)
        self.commit("fixed")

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
    method_prio = {name: idx for idx, name in enumerate(())}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    # Pre-warm gate_tests._BASE_FIXTURES once in the parent so fork workers reuse it via COW.
    warm = WorkflowYamlPushTests(work[0][1])
    warm.setUp()
    try:
        warm.tearDown()
    finally:
        warm.doCleanups()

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
        and os.environ.get('TEST_CMUX_NEXT_PREPUSH_WORKFLOW_YAML_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
