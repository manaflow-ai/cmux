#!/usr/bin/env python3
"""Behavioral tests for scripts/ci/submodule_forward_only.py."""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
import contextlib
import io
from unittest.mock import patch
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/submodule_forward_only.py"
import sys
sys.path.insert(0, str(ROOT / "scripts/ci"))
import submodule_forward_only  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _process_gone_importlib  # noqa: E402
from os import path as _process_gone_path  # noqa: E402
import multiprocessing
import threading
import time
_process_gone_spec = _process_gone_importlib.spec_from_file_location(
    "process_gone", _process_gone_path.join(_process_gone_path.dirname(_process_gone_path.abspath(__file__)), "process_gone.py"))
process_gone = _process_gone_importlib.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)


def git(*args: str, cwd: Path) -> str:
    result = subprocess.run(["git", *args], cwd=cwd, text=True, capture_output=True)
    if result.returncode:
        raise AssertionError(f"git {' '.join(args)} failed:\n{result.stdout}\n{result.stderr}")
    return result.stdout.strip()


class SubmoduleForwardOnlyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="submodule-forward-only-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.subrepo = self.root / "subrepo"
        self.superrepo = self.root / "superrepo"
        self.subrepo.mkdir()
        self.superrepo.mkdir()
        git("init", "-q", cwd=self.subrepo)
        git("config", "user.name", "Test", cwd=self.subrepo)
        git("config", "user.email", "test@example.com", cwd=self.subrepo)
        (self.subrepo / "file").write_text("A\n", encoding="utf-8")
        self.a = self.commit_sub("first subject")
        git("init", "-q", cwd=self.superrepo)
        git("config", "user.name", "Test", cwd=self.superrepo)
        git("config", "user.email", "test@example.com", cwd=self.superrepo)
        git("-c", "protocol.file.allow=always", "submodule", "add", str(self.subrepo), "deps/sample", cwd=self.superrepo)
        modules = (self.superrepo / ".gitmodules").read_text(encoding="utf-8")
        (self.superrepo / ".gitmodules").write_text(modules.replace('submodule "deps/sample"', 'submodule "sample-alias"'), encoding="utf-8")
        git("commit", "-qm", "base", cwd=self.superrepo)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)

    def commit_sub(self, subject: str) -> str:
        with (self.subrepo / "file").open("a", encoding="utf-8") as handle:
            handle.write(subject + "\n")
        git("add", "file", cwd=self.subrepo)
        git("commit", "-qm", subject, cwd=self.subrepo)
        return git("rev-parse", "HEAD", cwd=self.subrepo)

    def pointer(self, sha: str) -> None:
        git("-C", str(self.superrepo / "deps/sample"), "fetch", "-q", "origin", sha, cwd=self.superrepo)
        git("-C", str(self.superrepo / "deps/sample"), "checkout", "-q", sha, cwd=self.superrepo)
        git("add", "deps/sample", cwd=self.superrepo)
        git("commit", "-qm", f"point at {sha[:7]}", cwd=self.superrepo)

    def run_guard(self, *, marker: bool = False, remove_submodule: bool = False) -> subprocess.CompletedProcess[str]:
        if marker:
            git("commit", "--allow-empty", "-qm", "submodule-forward-only: allow deps/sample", cwd=self.superrepo)
        if remove_submodule:
            shutil.rmtree(self.superrepo / "deps/sample")
        return subprocess.run(
            ["python3", str(SCRIPT), "--base", self.base, "--head", "HEAD"],
            cwd=self.superrepo, text=True, capture_output=True,
            env={
                **os.environ,
                "GITHUB_TOKEN": "",
                "GH_TOKEN": "",
                # The fixture uses a local submodule URL. Production URLs are
                # HTTPS and never need this test-only transport allowance.
                "GIT_CONFIG_COUNT": "1",
                "GIT_CONFIG_KEY_0": "protocol.file.allow",
                "GIT_CONFIG_VALUE_0": "always",
            }, stdin=subprocess.DEVNULL
        )

    def test_unchanged_pointer_passes(self) -> None:
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_unchanged_pointer_does_not_need_a_submodule_checkout(self) -> None:
        # An unrelated guard run must stay cheap even when the submodule URL
        # is unavailable. The unchanged gitlink short-circuits before init.
        shutil.rmtree(self.superrepo / "deps/sample")
        modules = (self.superrepo / ".gitmodules").read_text(encoding="utf-8")
        (self.superrepo / ".gitmodules").write_text(
            modules.replace(str(self.subrepo), "/unavailable/subrepo"), encoding="utf-8"
        )
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_forward_bump_passes(self) -> None:
        b = self.commit_sub("forward subject")
        self.pointer(b)
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_uses_merge_base_instead_of_base_tip(self) -> None:
        b = self.commit_sub("main-only bump")
        self.pointer(b)
        base_tip = git("rev-parse", "HEAD", cwd=self.superrepo)
        branch_point = self.base
        git("checkout", "-q", "-b", "feature", branch_point, cwd=self.superrepo)
        result = subprocess.run(
            ["python3", str(SCRIPT), "--base", base_tip, "--head", "HEAD"],
            cwd=self.superrepo, text=True, capture_output=True,
            env={**os.environ, "GITHUB_TOKEN": "", "GH_TOKEN": ""}, stdin=subprocess.DEVNULL
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("unchanged", result.stdout)

    def test_submodule_added_on_branch_passes(self) -> None:
        git("-c", "protocol.file.allow=always", "submodule", "add", str(self.subrepo), "deps/new", cwd=self.superrepo)
        git("commit", "-qm", "add submodule", cwd=self.superrepo)
        result = self.run_guard()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("submodule added", result.stdout)

    def test_backward_move_fails_with_actionable_detail(self) -> None:
        b = self.commit_sub("dropped subject")
        self.pointer(b)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)
        git("-C", str(self.subrepo), "checkout", "-q", self.a, cwd=self.superrepo)
        self.pointer(self.a)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("backward", result.stderr)
        self.assertIn("dropped subject", result.stderr)
        self.assertIn("merge main into the branch", result.stderr)

    def test_diverged_move_fails(self) -> None:
        b = self.commit_sub("base-only subject")
        self.pointer(b)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)
        git("-C", str(self.subrepo), "checkout", "-q", self.a, cwd=self.superrepo)
        c = self.commit_sub("new-only subject")
        self.pointer(c)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("diverged", result.stderr)

    def test_shallow_clone_defers_forward_move_to_github(self) -> None:
        # CI checks submodules out shallow, so a forward bump's shared history
        # is missing locally and must not read as divergence.
        b = self.commit_sub("base subject")
        c = self.commit_sub("new subject")
        git("config", "uploadpack.allowAnySHA1InWant", "true", cwd=self.subrepo)
        shallow = self.root / "shallow"
        git("clone", "-q", "--depth", "1", f"file://{self.subrepo}", str(shallow), cwd=self.root)
        git("fetch", "-q", "--depth", "1", "origin", b, cwd=shallow)
        self.assertEqual(git("rev-parse", "--is-shallow-repository", cwd=shallow), "true")
        self.assertIsNone(submodule_forward_only.local_relation(str(shallow), b, c))

    def test_removed_submodule_is_reinitialized_and_backward_move_fails(self) -> None:
        b = self.commit_sub("unavailable subject")
        self.pointer(b)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)
        git("-C", str(self.subrepo), "checkout", "-q", self.a, cwd=self.superrepo)
        self.pointer(self.a)
        result = self.run_guard(remove_submodule=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("backward", result.stderr)

    def test_undecidable_ancestry_fails_closed(self) -> None:
        b = self.commit_sub("unavailable ancestry")
        self.pointer(b)
        stderr = io.StringIO()
        previous = os.getcwd()
        os.chdir(self.superrepo)
        try:
            with contextlib.redirect_stderr(stderr), \
                 patch.object(sys, "argv", [str(SCRIPT), "--base", self.base, "--head", "HEAD"]), \
                 patch.object(submodule_forward_only, "initialize_changed_submodule", return_value=True), \
                 patch.object(submodule_forward_only, "local_relation", return_value=None), \
                 patch.object(submodule_forward_only, "github_relation", return_value=None), \
                 patch.object(submodule_forward_only, "deepened_relation", return_value=None):
                status = submodule_forward_only.main()
        finally:
            os.chdir(previous)
        self.assertNotEqual(status, 0)
        self.assertIn("could not determine ancestry", stderr.getvalue())

    def test_changed_pointer_initializes_missing_submodule(self) -> None:
        # The guard checkout starts without submodules. A changed pin must
        # still be checked locally when its shallow repository can be restored.
        b = self.commit_sub("changed pin subject")
        self.pointer(b)
        result = self.run_guard(remove_submodule=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_changed_pointer_init_failure_fails_closed(self) -> None:
        b = self.commit_sub("unavailable changed pin")
        self.pointer(b)
        modules = (self.superrepo / ".gitmodules").read_text(encoding="utf-8")
        (self.superrepo / ".gitmodules").write_text(
            modules.replace(str(self.subrepo), "/unavailable/subrepo"), encoding="utf-8"
        )
        result = self.run_guard(remove_submodule=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not initialize changed submodule", result.stderr)

    def test_shallow_clone_gap_is_not_divergence(self) -> None:
        # CI checks submodules out shallowly. When a forward bump spans more
        # history than the clone holds, both commits exist locally but no
        # ancestry connects them; the local check must defer to GitHub.
        self.commit_sub("middle subject")
        tip = self.commit_sub("tip subject")
        shallow = self.root / "shallow"
        git("-c", "protocol.file.allow=always", "clone", "-q", "--depth", "1",
            f"file://{self.subrepo}", str(shallow), cwd=self.root)
        git("fetch", "-q", "--depth", "1", "origin", self.a, cwd=shallow)
        self.assertEqual(git("rev-parse", "--is-shallow-repository", cwd=shallow), "true")
        self.assertIsNone(submodule_forward_only.local_relation(str(shallow), self.a, tip))

    def shallow_clone(self, name: str, *extra: str) -> Path:
        clone = self.root / name
        git("-c", "protocol.file.allow=always", "clone", "-q", "--depth", "1",
            f"file://{self.subrepo}", str(clone), cwd=self.root)
        for sha in extra:
            git("fetch", "-q", "--depth", "1", "origin", sha, cwd=clone)
        self.assertEqual(git("rev-parse", "--is-shallow-repository", cwd=clone), "true")
        return clone

    def test_shallow_gap_is_decided_from_fetched_history_when_github_cannot(self) -> None:
        # The GitHub compare fails whenever the Actions token is out of API
        # quota. A forward bump whose old pin is deeper than the shallow
        # clone must then be decided from fetched history, not fail as
        # undecidable; a backward one must still read as backward.
        self.commit_sub("middle subject")
        tip = self.commit_sub("tip subject")
        forward = self.shallow_clone("shallow-forward", self.a)
        self.assertIsNone(submodule_forward_only.local_relation(str(forward), self.a, tip))
        self.assertEqual(submodule_forward_only.deepened_relation(str(forward), self.a, tip), "forward")
        backward = self.shallow_clone("shallow-backward", self.a)
        self.assertEqual(submodule_forward_only.deepened_relation(str(backward), tip, self.a), "backward")

    def test_deepening_leaves_a_complete_clone_to_the_local_check(self) -> None:
        # Only a shallow clone lacks history; a complete one already had its answer.
        self.assertIsNone(submodule_forward_only.deepened_relation(str(self.subrepo), self.a, self.a))

    def test_declared_rollback_passes(self) -> None:
        b = self.commit_sub("intentional rollback")
        self.pointer(b)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)
        git("-C", str(self.subrepo), "checkout", "-q", self.a, cwd=self.superrepo)
        self.pointer(self.a)
        result = self.run_guard(marker=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("declared", result.stdout)

    def test_rollback_marker_for_another_path_does_not_excuse_this_path(self) -> None:
        b = self.commit_sub("intentional rollback")
        self.pointer(b)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)
        git("-C", str(self.subrepo), "checkout", "-q", self.a, cwd=self.superrepo)
        self.pointer(self.a)
        git("commit", "--allow-empty", "-qm", "submodule-forward-only: allow vendor/bonsplit", cwd=self.superrepo)
        result = self.run_guard()
        self.assertNotEqual(result.returncode, 0)


class GitHubRelationTests(unittest.TestCase):
    class Response:
        def __init__(self, payload: dict) -> None:
            self.payload = payload

        def __enter__(self):
            return self

        def __exit__(self, *_args):
            return False

        def read(self):
            import json
            return json.dumps(self.payload).encode()

    def relation(self, payload: dict) -> str | None:
        with patch.object(submodule_forward_only, "urlopen", return_value=self.Response(payload)) as opener:
            relation = submodule_forward_only.github_relation(
                "https://github.com/example/sample.git", "newsha", "basesha"
            )
            request = opener.call_args.args[0]
            self.assertIn("/compare/newsha...basesha", request.full_url)
            return relation

    def test_identical_compare(self) -> None:
        self.assertEqual(self.relation({"status": "identical", "ahead_by": 0, "behind_by": 0}), "unchanged")

    def test_forward_compare_direction(self) -> None:
        self.assertEqual(self.relation({"status": "behind", "ahead_by": 0, "behind_by": 4}), "forward")

    def test_backward_compare_direction(self) -> None:
        self.assertEqual(self.relation({"status": "ahead", "ahead_by": 4, "behind_by": 0}), "backward")

    def test_diverged_compare_is_not_forward(self) -> None:
        self.assertEqual(self.relation({"status": "diverged", "ahead_by": 1, "behind_by": 1593}), "diverged")


class InitTimeoutTests(unittest.TestCase):
    """A busy runner makes the shallow submodule clone slower, never red on its own (cmux#41742's class).

    Each case fakes a slow `git submodule update`: the guard's run() answers it with the timeout's exit 124.
    """

    # The same fixture, without running SubmoduleForwardOnlyTests' cases a second time.
    setUp = SubmoduleForwardOnlyTests.setUp
    commit_sub = SubmoduleForwardOnlyTests.commit_sub
    pointer = SubmoduleForwardOnlyTests.pointer

    def guard_in_process(self, timeouts: int) -> tuple[int, str, list[float]]:
        """main() in the superrepo, with the first TIMEOUTS submodule updates timing out. Returns (exit code,
        stderr, the limit each submodule update got)."""
        real = submodule_forward_only.run
        limits: list[float] = []

        def slow(*args: str, cwd: str | None = None, timeout: float = submodule_forward_only.FETCH_TIMEOUT_SECONDS):
            if args[:3] == ("git", "submodule", "update"):
                limits.append(timeout)
                if len(limits) <= timeouts:
                    return subprocess.CompletedProcess(args, 124, stdout="", stderr="command timed out")
            return real(*args, cwd=cwd, timeout=timeout)

        env = {"GITHUB_TOKEN": "", "GH_TOKEN": "", "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "protocol.file.allow",
               "GIT_CONFIG_VALUE_0": "always"}
        here = os.getcwd()
        err = io.StringIO()
        try:
            os.chdir(self.superrepo)
            with patch.object(submodule_forward_only, "run", slow), patch.dict(os.environ, env), \
                    patch.object(sys, "argv", ["submodule_forward_only.py", "--base", self.base, "--head", "HEAD"]), \
                    contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                code = submodule_forward_only.main()
        finally:
            os.chdir(here)
        return code, err.getvalue(), limits

    def test_an_untouched_submodule_never_waits_on_a_clone(self) -> None:
        shutil.rmtree(self.superrepo / "deps/sample")
        code, err, limits = self.guard_in_process(timeouts=99)
        self.assertEqual((code, limits), (0, []), err)

    def test_a_timed_out_update_is_retried_once_with_a_longer_limit(self) -> None:
        self.pointer(self.commit_sub("forward subject"))
        shutil.rmtree(self.superrepo / "deps/sample")
        code, err, limits = self.guard_in_process(timeouts=1)
        self.assertEqual(code, 0, err)
        self.assertEqual(len(limits), 2, limits)
        self.assertGreater(limits[1], limits[0])

    def test_a_changed_submodule_that_times_out_twice_fails_and_says_it_timed_out(self) -> None:
        """The change moved this gitlink, so the guard cannot pass it unjudged: it fails, naming the timeout."""
        self.pointer(self.commit_sub("forward subject"))
        shutil.rmtree(self.superrepo / "deps/sample")
        code, err, limits = self.guard_in_process(timeouts=2)
        self.assertEqual(code, 1, err)
        self.assertEqual(len(limits), 2, limits)
        self.assertIn(f"timed out after {limits[0]:g} s and again after {limits[1]:g} s", err)



# A stand-in for ssh (GIT_SSH, simple variant: HOST COMMAND). Its first connection waits SLOW_SECONDS before it
# serves, as a slow transport does; later ones serve at once. Each records its pid, so a test can see whether the
# guard left it running.
SLOW_SSH = """#!/bin/sh
echo $$ >> "$SLOW_SSH_PIDS"
if mkdir "$SLOW_SSH_MARK" 2>/dev/null; then sleep "$SLOW_SSH_SECONDS"; fi
exec sh -c "$2"
"""


class SlowTransportTests(unittest.TestCase):
    """A timed-out submodule clone is stopped whole before the retry (cmux#41752 review F1).

    run() stopped only `git submodule update` itself: the `git clone` under it and its transport kept running, and
    the retry, over the same half-made checkout, failed at once with "Unable to find current revision in submodule
    path" while the first clone was still going. Real git over a real slow transport here, no mock: the submodule's
    URL goes through SLOW_SSH, whose first connection outlasts the first limit.
    """

    setUp = SubmoduleForwardOnlyTests.setUp
    commit_sub = SubmoduleForwardOnlyTests.commit_sub
    pointer = SubmoduleForwardOnlyTests.pointer

    SLOW_SECONDS = 6

    def slow_remote(self) -> dict[str, str]:
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        ssh = bin_dir / "slow-ssh"
        ssh.write_text(SLOW_SSH, encoding="utf-8")
        ssh.chmod(0o755)
        self.pids = self.root / "ssh.pids"
        self.addCleanup(self.stop_leftovers)
        modules = (self.superrepo / ".gitmodules").read_text(encoding="utf-8")
        (self.superrepo / ".gitmodules").write_text(
            modules.replace(f"url = {self.subrepo}", f"url = slowhost:{self.subrepo}"), encoding="utf-8")
        git("commit", "-qam", "submodule over the slow transport", cwd=self.superrepo)
        # As GitHub serves it: a commit fetched by id, and a blob filter for the guard's deepening fetch.
        git("config", "uploadpack.allowReachableSHA1InWant", "true", cwd=self.subrepo)
        git("config", "uploadpack.allowFilter", "true", cwd=self.subrepo)
        self.base = git("rev-parse", "HEAD", cwd=self.superrepo)
        return {"GIT_SSH": str(ssh), "GIT_SSH_VARIANT": "simple", "SLOW_SSH_PIDS": str(self.pids),
                "SLOW_SSH_MARK": str(self.root / "ssh.first"), "SLOW_SSH_SECONDS": str(self.SLOW_SECONDS),
                "GITHUB_TOKEN": "", "GH_TOKEN": ""}

    def transport_pids(self) -> list[int]:
        return [int(line) for line in self.pids.read_text().split()] if self.pids.exists() else []

    def stop_leftovers(self) -> None:
        """Only the stand-ins this test started, by the pids they wrote."""
        for pid in self.transport_pids():
            try:
                os.kill(pid, 9)
            except (ProcessLookupError, PermissionError):
                pass

    def test_a_timed_out_clone_is_stopped_whole_and_the_retry_succeeds(self) -> None:
        env = self.slow_remote()
        self.pointer(self.commit_sub("forward subject"))
        shutil.rmtree(self.superrepo / "deps/sample")
        here = os.getcwd()
        err = io.StringIO()
        try:
            os.chdir(self.superrepo)
            with patch.object(submodule_forward_only, "INIT_TIMEOUT_SECONDS", 2), \
                    patch.object(submodule_forward_only, "RETRY_INIT_TIMEOUT_SECONDS", 60), \
                    patch.dict(os.environ, env), \
                    patch.object(sys, "argv", ["submodule_forward_only.py", "--base", self.base, "--head", "HEAD"]), \
                    contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                code = submodule_forward_only.main()
        finally:
            os.chdir(here)
        pids = self.transport_pids()
        self.assertTrue(pids, f"the clone never reached the transport:\n{err.getvalue()}")
        self.assertTrue(process_gone.died(pids[0]), "the timed-out clone's transport is still running after the guard")
        self.assertEqual(code, 0, err.getvalue())
        self.assertIn("timed out after 2 s", err.getvalue())

    def test_gitlinks_batches_ls_tree_and_matches_gitlink(self) -> None:
        git("-c", "protocol.file.allow=always", "submodule", "add", str(self.subrepo), "deps/second", cwd=self.superrepo)
        git("commit", "-qm", "add second submodule", cwd=self.superrepo)
        here = os.getcwd()
        try:
            os.chdir(self.superrepo)
            batched_base = submodule_forward_only.gitlinks(self.base, ["deps/sample", "deps/second"])
            batched_head = submodule_forward_only.gitlinks("HEAD", ["deps/sample", "deps/second"])
            self.assertEqual(batched_base, {"deps/sample": self.a, "deps/second": None})
            self.assertEqual(batched_head, {"deps/sample": self.a, "deps/second": self.a})
        finally:
            os.chdir(here)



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
        and os.environ.get('TEST_SUBMODULE_FORWARD_ONLY_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
