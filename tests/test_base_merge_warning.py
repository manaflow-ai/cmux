#!/usr/bin/env python3
"""A base merge pushed while the PR's CI runs gets a warning, and nothing else does.

A push cancels every job still running on the old head; on 2026-10-21 base-merge
pushes cut 167 Mac runner-minutes in 55 minutes. scripts/ci/base_merge_warning.py
warns from the pre-push hook and from a Claude Code hook on update-branch calls.
It never refuses a push or a command, and stays quiet when GitHub can't be read.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import multiprocessing
import sys
import threading
import time
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


SOURCE = Path(__file__).resolve().parents[1]
WARNING = SOURCE / "scripts/ci/base_merge_warning.py"
HOOK = SOURCE / "scripts/ci/base-merge-warning-hook.sh"
FAKE_GH = """#!/bin/sh
echo "$*" >> "$GH_LOG"
case "$*" in
  *check-runs*) cat "$GH_RUNNING" ;;
  *pulls/*) echo "$GH_HEAD" ;;
esac
exit "${GH_EXIT:-0}"
"""


class BaseMergeWarningTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="cmux-base-merge-warning-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.repo = self.root / "repo"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text(FAKE_GH)
        (bin_dir / "gh").chmod(0o755)
        self.running = self.root / "running"
        self.running.write_text("3\n")
        self.gh_log = self.root / "gh.log"
        self.gh_log.write_text("")
        global_config = self.root / "gitconfig"
        global_config.write_text("[user]\n\tname = Fixture\n\temail = fixture@example.com\n")
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        git_fixture_env.without_auto_maintenance(self.env)
        self.env.update(PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", HOME=str(self.root),
                        GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=str(global_config),
                        GH_LOG=str(self.gh_log), GH_RUNNING=str(self.running), GH_HEAD="f" * 40)

        self.git("init", "-q", "-b", "feat-cmux-next", str(self.repo), cwd=self.root)
        self.git("remote", "add", "origin", "https://github.com/manaflow-ai/cmux.git")
        self.commit("base.txt", "base\n")
        self.git("switch", "-q", "-c", "topic")
        self.commit("topic.txt", "topic\n")
        self.old_head = self.rev("HEAD")
        self.git("update-ref", "refs/remotes/origin/topic", self.old_head)
        self.git("switch", "-q", "feat-cmux-next")
        self.commit("base.txt", "base moved\n")
        # The base's own history has merges too; a base merge brings them in, and they are not the branch's.
        self.git("switch", "-q", "-c", "side")
        self.commit("side.txt", "side\n")
        self.git("switch", "-q", "feat-cmux-next")
        self.git("merge", "-q", "--no-ff", "--no-edit", "side")
        self.git("update-ref", "refs/remotes/origin/feat-cmux-next", self.rev("HEAD"))
        self.git("switch", "-q", "topic")

    def git(self, *args, cwd=None):
        return subprocess.run(["git", *args], cwd=cwd or self.repo, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def rev(self, ref):
        return self.git("rev-parse", ref)

    def commit(self, name, text):
        (self.repo / name).write_text(text)
        self.git("add", name)
        self.git("commit", "-q", "-m", f"change {name}")

    def merge_base(self):
        self.git("merge", "-q", "--no-edit", "origin/feat-cmux-next")
        return self.rev("HEAD")

    def pre_push(self, local, branch="topic", remote=None):
        remote = remote or self.old_head
        line = f"refs/heads/{branch} {local} refs/heads/{branch} {remote}\n"
        return subprocess.run(["python3", "-I", str(WARNING), "--pre-push", "--repo", str(self.repo)],
                              input=line, env=self.env, capture_output=True, text=True, timeout=60)

    def claude_hook(self, command):
        payload = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}, "cwd": str(self.repo)})
        return subprocess.run(["bash", str(HOOK)], input=payload, env=self.env, capture_output=True,
                              text=True, timeout=60)

    def test_a_clean_base_merge_while_checks_run_warns_and_still_pushes(self):
        done = self.pre_push(self.merge_base())
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("merges the base into topic while 3 check(s)", done.stderr)
        self.assertIn(self.old_head[:12], done.stderr)
        self.assertIn(f"commits/{self.old_head}/check-runs", self.gh_log.read_text())

    def test_no_warning_once_the_old_heads_checks_finished(self):
        self.running.write_text("0\n")
        done = self.pre_push(self.merge_base())
        self.assertEqual((done.returncode, done.stderr), (0, ""))

    def test_an_ordinary_commit_never_asks_github(self):
        self.commit("topic.txt", "more\n")
        done = self.pre_push(self.rev("HEAD"))
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertEqual(self.gh_log.read_text(), "")

    def test_a_merge_that_changes_more_than_the_base_is_not_a_clean_base_merge(self):
        self.git("merge", "-q", "--no-commit", "origin/feat-cmux-next")
        (self.repo / "fix.txt").write_text("resolved by hand\n")
        self.git("add", "fix.txt")
        self.git("commit", "-q", "--no-edit")
        done = self.pre_push(self.rev("HEAD"))
        self.assertEqual((done.returncode, done.stderr), (0, ""))

    def test_a_push_to_the_base_branch_or_a_new_branch_is_left_alone(self):
        merge = self.merge_base()
        for done in (self.pre_push(merge, branch="feat-cmux-next"), self.pre_push(merge, remote="0" * 40)):
            self.assertEqual((done.returncode, done.stderr), (0, ""))

    def test_github_unreadable_means_no_warning_and_no_failure(self):
        self.env["GH_EXIT"] = "1"
        done = self.pre_push(self.merge_base())
        self.assertEqual((done.returncode, done.stderr), (0, ""))

    def test_github_unreadable_is_asked_once_per_push(self):
        # cmux#41715 review: a down or signed-out gh cost its 15 s limit once per pushed branch with a base merge.
        self.env["GH_EXIT"] = "1"
        merge = self.merge_base()
        lines = "".join(f"refs/heads/{branch} {merge} refs/heads/{branch} {self.old_head}\n"
                        for branch in ("topic", "topic-2", "topic-3"))
        done = subprocess.run(["python3", "-I", str(WARNING), "--pre-push", "--repo", str(self.repo)],
                              input=lines, env=self.env, capture_output=True, text=True, timeout=60)
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        self.assertEqual(len(self.gh_log.read_text().splitlines()), 1, self.gh_log.read_text())

    def test_update_branch_while_checks_run_adds_context_without_blocking(self):
        done = self.claude_hook("gh api -X PUT repos/manaflow-ai/cmux/pulls/22801/update-branch")
        self.assertEqual(done.returncode, 0, done.stderr)
        output = json.loads(done.stdout)["hookSpecificOutput"]
        self.assertEqual(output["hookEventName"], "PreToolUse")
        self.assertNotIn("permissionDecision", output)
        self.assertIn("update-branch on #22801 cancels the 3 check(s)", output["additionalContext"])
        self.assertIn(f"commits/{'f' * 40}/check-runs", self.gh_log.read_text())

    def test_other_update_branch_forms_warn_too(self):
        for command in ("gh pr update-branch 22801", "gh pr update-branch -R manaflow-ai/cmux 22801",
                        "gh api -X PUT repos/{owner}/{repo}/pulls/22801/update-branch"):
            with self.subTest(command=command):
                self.gh_log.write_text("")
                done = self.claude_hook(command)
                self.assertIn("update-branch on #22801", json.loads(done.stdout)["hookSpecificOutput"]["additionalContext"])
                self.assertIn("repos/manaflow-ai/cmux/pulls/22801", self.gh_log.read_text())

    def test_update_branch_with_nothing_running_says_nothing(self):
        self.running.write_text("0\n")
        done = self.claude_hook("gh api -X PUT repos/manaflow-ai/cmux/pulls/22801/update-branch")
        self.assertEqual((done.returncode, done.stdout), (0, ""))

    def test_other_commands_exit_before_asking_github(self):
        done = self.claude_hook("gh pr view 22801")
        self.assertEqual((done.returncode, done.stdout), (0, ""))
        self.assertEqual(self.gh_log.read_text(), "")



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
        and os.environ.get('TEST_BASE_MERGE_WARNING_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
