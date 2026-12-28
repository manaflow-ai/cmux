"""gh-merge-green --revert: one command opens a revert PR for a merged PR and lands it.

The cases run scripts/ci/revert_pr.py against real temporary git repositories and a fake gh
on PATH, so the revert commit, the pushed branch and the PR request are the real ones.
"""
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import multiprocessing
import threading
import time
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "scripts/ci/revert_pr.py"
REPO = "o/r"

FAKE_GH = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    state_path = os.environ["FAKE_GH_STATE"]
    state = json.load(open(state_path))
    state["calls"].append(sys.argv[1:])
    json.dump(state, open(state_path, "w"))
    args = sys.argv[1:]
    if args[:2] == ["pr", "view"]:
        print(json.dumps(state["pr"]))
    elif args[:2] == ["pr", "list"]:
        print(json.dumps(state["open_reverts"]))
    elif args[:2] == ["pr", "create"]:
        print("https://github.com/o/r/pull/99")
    elif args[:2] == ["pr", "checks"]:
        pass
    else:
        sys.exit("fake gh: unexpected " + " ".join(args))
    ''')


def git(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class RevertTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.origin = self.tmp / "origin.git"
        git_fixture_env.init_repo(self.origin, "--bare", "-b", "main", cwd=self.tmp)
        self.checkout = self.tmp / "checkout"
        git(self.tmp, "clone", "-q", str(self.origin), str(self.checkout))
        for key, value in (("user.name", "T"), ("user.email", "t@example.com")):
            git(self.checkout, "config", key, value)
        self.commit("a.txt", "one\n", "base")
        self.merged = self.commit("a.txt", "two\n", "fix: a nit (#7)")
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text(FAKE_GH)
        (bin_dir / "gh").chmod(0o755)
        self.merge_log = self.tmp / "merge.log"
        merge = bin_dir / "merge"
        merge.write_text(f"#!/bin/sh\necho \"$@\" >> {self.merge_log}\n")
        merge.chmod(0o755)
        self.state = self.tmp / "gh.json"
        self.write_state(state="MERGED", open_reverts=[])
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_GH_STATE=str(self.state),
                        GH_REVERT_MERGE_CMD=str(merge), GIT_AUTHOR_NAME="T", GIT_AUTHOR_EMAIL="t@example.com",
                        GIT_COMMITTER_NAME="T", GIT_COMMITTER_EMAIL="t@example.com")

    def commit(self, name, text, message):
        (self.checkout / name).write_text(text)
        git(self.checkout, "add", name)
        git(self.checkout, "commit", "-q", "-m", message)
        git(self.checkout, "push", "-q", "origin", "main")
        return git(self.checkout, "rev-parse", "HEAD")

    def write_state(self, state, open_reverts):
        pr = {"number": 7, "state": state, "title": "fix: a nit", "baseRefName": "main",
              "mergeCommit": {"oid": self.merged} if state == "MERGED" else None,
              "body": "## Summary\n\nA nit.\n\n## Changelog\n\nFixed: the nit.\n"}
        self.state.write_text(json.dumps({"pr": pr, "open_reverts": open_reverts, "calls": []}))

    def run_tool(self, *extra):
        return subprocess.run([sys.executable, str(TOOL), f"{REPO}#7", "--checkout", str(self.checkout), *extra],
                              env=self.env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def calls(self):
        return json.loads(self.state.read_text())["calls"]

    def test_a_merged_pr_gets_a_revert_pr_that_lands_through_gh_merge_green(self):
        result = self.run_tool()
        self.assertEqual(result.returncode, 0, result.stderr)
        tip = git(self.origin, "rev-parse", "refs/heads/revert/pr-7")
        self.assertEqual(git(self.origin, "show", f"{tip}:a.txt"), "one")
        self.assertEqual(git(self.origin, "rev-parse", f"{tip}^"), git(self.origin, "rev-parse", "main"))
        message = git(self.origin, "log", "-1", "--format=%B", tip)
        self.assertIn('Revert "fix: a nit" (#7)', message)
        self.assertIn(f"This reverts commit {self.merged}.", message)
        create = next(c for c in self.calls() if c[:2] == ["pr", "create"])
        self.assertEqual(create[create.index("--base") + 1], "main")
        self.assertEqual(create[create.index("--head") + 1], "revert/pr-7")
        body = create[create.index("--body") + 1]
        self.assertIn("Reverts #7", body)
        self.assertIn("## Changelog", body)
        self.assertEqual(self.merge_log.read_text().split(), [f"{REPO}#99"])

    def test_an_unmerged_pr_is_refused(self):
        self.write_state(state="OPEN", open_reverts=[])
        result = self.run_tool()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not merged", result.stderr)
        self.assertEqual(git(self.origin, "branch", "--list", "revert/pr-7"), "")
        self.assertFalse(self.merge_log.exists())

    def test_a_conflicting_revert_names_the_files_and_pushes_nothing(self):
        self.commit("a.txt", "three\n", "later change")
        result = self.run_tool()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("a.txt", result.stderr)
        self.assertEqual(git(self.origin, "branch", "--list", "revert/pr-7"), "")
        self.assertFalse(any(c[:2] == ["pr", "create"] for c in self.calls()))
        self.assertEqual(git(self.checkout, "status", "--porcelain"), "")

    def test_an_open_revert_pr_is_landed_instead_of_a_second_one(self):
        self.write_state(state="MERGED", open_reverts=[{"number": 42}])
        result = self.run_tool()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(c[:2] == ["pr", "create"] for c in self.calls()))
        self.assertEqual(self.merge_log.read_text().split(), [f"{REPO}#42"])

    def test_gh_merge_green_revert_runs_the_revert_tool(self):
        result = subprocess.run(["bash", str(ROOT / "scripts/gh-merge-green"), "--revert", "--help"],
                                env=dict(os.environ, GH_MERGE_GREEN_NO_AUTO_UPDATE="1"), capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("revert", result.stdout.lower())
        self.assertIn("OWNER/REPO#NUMBER", result.stdout)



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
        and os.environ.get('TEST_GH_MERGE_GREEN_REVERT_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
