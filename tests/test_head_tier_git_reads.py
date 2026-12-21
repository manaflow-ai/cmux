#!/usr/bin/env python3
"""head_tier.py reads the same-patch diffs from the job's checkout (git), and a settled fact about a fixed commit once.

The compare API's two reads per head and the runs, statuses and checks reads of a previous head went out on the job
token's shared REST hour; it ran dry 2026-12-10 11:21Z..12:03Z and the nightly's "Take the prebuilt app" took a 403.
This is the detector: the diff key needs no API call, the key equals the API key's meaning (same change on a newer base
is the same key), and a cached fact decides the tier exactly as a fresh read does.
"""
from __future__ import annotations

import functools
import inspect
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import traceback
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import head_tier  # noqa: E402

GIT_ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_CONFIG_SYSTEM": os.devnull}


def git(cwd: str, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=GIT_ENV, check=True, capture_output=True, text=True, timeout=60).stdout.strip()


def commit(cwd: str, message: str, **files: str) -> str:
    for name, body in files.items():
        path = Path(cwd, name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body)
    git(cwd, "add", "-A")
    git(cwd, "commit", "-q", "-m", message)
    return git(cwd, "rev-parse", "HEAD")


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        outcome = self._case_results[fn.__name__]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_CLS = None


def _run_fork_case(name: str):
    assert _FORK_CLS is not None
    inst = _FORK_CLS(methodName=name)
    inst._running_in_pool = True
    try:
        try:
            inst.setUp()
            try:
                getattr(inst, name)()
            finally:
                inst.tearDown()
        finally:
            inst.doCleanups()
        return name, None
    except unittest.SkipTest as exc:
        return name, ("skip", str(exc))
    except BaseException:
        return name, ("fail", traceback.format_exc())


def _run_cases_in_fork_pool(cls, case_names, max_workers: int):
    global _FORK_CLS
    prev = _FORK_CLS
    _FORK_CLS = cls
    try:
        workers = min(_usable_cpus(), len(case_names), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    items = pool.map(_run_fork_case, case_names)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(items)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(name) for name in case_names)
    finally:
        _FORK_CLS = prev


class LocalPatchKeyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._template_tmp = tempfile.mkdtemp(prefix="head-tier-git-template-")
        cls.addClassCleanup(shutil.rmtree, cls._template_tmp, True)
        o = cls._template_origin = os.path.join(cls._template_tmp, "origin")
        os.makedirs(o)
        git(o, "init", "-q", "-b", "main")
        git(o, "config", "uploadpack.allowAnySHA1InWant", "true")
        git(o, "config", "uploadpack.allowFilter", "true")
        base0 = commit(o, "base0", **{"a.py": "one\ntwo\nthree\n", "b.py": "x\n"})
        git(o, "checkout", "-q", "-b", "pr", base0)
        cls._first = commit(o, "own change", **{"a.py": "one\nTWO\nthree\n"})
        git(o, "checkout", "-q", "main")
        cls._base1 = commit(o, "base moves", **{"b.py": "x\ny\n", "late.txt": "late", "a.py": "one\ntwo\nthree\nfour\n"})
        # the same own change rebased onto the newer base
        git(o, "checkout", "-q", "-b", "pr-rebased", cls._base1)
        cls._rebased = commit(o, "own change", **{"a.py": "one\nTWO\nthree\nfour\n"})
        git(o, "checkout", "-q", "-b", "pr-other", cls._base1)
        cls._other = commit(o, "other change", **{"a.py": "one\nTHREE\nthree\nfour\n"})
        git(o, "checkout", "-q", "main")
        shutil.rmtree(os.path.join(o, ".git", "hooks"), ignore_errors=True)
        # CI's checkout: shallow, commits only
        clone = cls._template_clone = os.path.join(cls._template_tmp, "clone")
        os.makedirs(clone)
        git(clone, "init", "-q", "-b", "main")
        git(clone, "remote", "add", "origin", f"file://{o}")
        git(clone, "fetch", "-q", "--depth=1", "--no-tags", "--filter=blob:none", "origin", "main")
        git(clone, "update-ref", "refs/heads/main", "FETCH_HEAD")
        shutil.rmtree(os.path.join(clone, ".git", "hooks"), ignore_errors=True)
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=6)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False):
            return
        head_tier.FETCHED.clear()
        head_tier.BASE_TIPS.clear()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.origin = self._template_origin
        self.first = self._first
        self.base1 = self._base1
        self.rebased = self._rebased
        self.other = self._other
        self.clone = os.path.join(self.tmp.name, "clone")
        shutil.copytree(self._template_clone, self.clone)
        self.cwd = os.getcwd()
        os.chdir(self.clone)
        self.addCleanup(os.chdir, self.cwd)

    def key(self, sha: str, base: str = "main", blobs: bool = False) -> str | None:
        return head_tier.own_patch_key("manaflow-ai/cmux", base, sha, "", blobs=blobs)

    @_fork_case
    def test_a_rebase_of_the_same_change_has_the_same_key_and_another_change_does_not(self) -> None:
        first, rebased, other = self.key(self.first), self.key(self.rebased), self.key(self.other)
        self.assertIsNotNone(first)
        self.assertEqual(first, rebased)
        self.assertNotEqual(first, other)

    @_fork_case
    def test_the_key_needs_no_api_call(self) -> None:
        with mock.patch("urllib.request.urlopen", side_effect=AssertionError("api call")), \
                mock.patch.object(head_tier, "read_with_spares", side_effect=AssertionError("api call")):
            self.assertIsNotNone(self.key(self.first))
        source = "".join(inspect.getsource(f) for f in (head_tier.own_patch_key, head_tier.local_compare))
        self.assertIsNone(re.search(r"urlopen|api\.github|deadline_http|gh_http|read_with_spares|\bGH_TOKEN\b", source))

    @_fork_case
    def test_blobs_tell_a_base_change_merged_into_the_same_file(self) -> None:
        self.assertEqual(self.key(self.first, blobs=True), self.key(self.first, blobs=True))
        self.assertNotEqual(self.key(self.first, blobs=True), self.key(self.rebased, blobs=True))

    @_fork_case
    def test_a_commit_base_is_read_too(self) -> None:
        self.assertEqual(self.key(self.rebased, base=self.base1), self.key(self.rebased, base="main"))

    @_fork_case
    def test_a_diff_that_is_not_whole_has_no_key(self) -> None:
        o = self.origin = os.path.join(self.tmp.name, "origin")
        shutil.copytree(self._template_origin, o)
        git(self.clone, "remote", "set-url", "origin", f"file://{o}")
        git(o, "checkout", "-q", "-b", "binary", self.base1)
        Path(o, "x.bin").write_bytes(bytes(range(256)) * 4)
        git(o, "add", "-A")
        git(o, "commit", "-q", "-m", "bin")
        binary = git(o, "rev-parse", "HEAD")
        git(o, "checkout", "-q", "-b", "many", self.base1)
        many = commit(o, "many", **{f"m{i}.txt": "x" for i in range(300)})
        git(o, "checkout", "-q", "main")
        self.assertIsNone(self.key(binary))
        self.assertIsNone(self.key(many))
        self.assertIsNone(self.key("a" * 40))

    @_fork_case
    def test_same_patch_facts_decide_a_rebase_from_git_and_the_cached_runs(self) -> None:
        event = {"before": self.first, "pull_request": {"head": {"sha": self.rebased}, "base": {"ref": "main"}}}
        runs = [{"id": 1, "name": "CI", "path": ".github/workflows/ci.yml", "status": "completed",
                 "conclusion": "success", "run_number": 1}]
        with mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "manaflow-ai/cmux"}), \
                mock.patch("urllib.request.urlopen", side_effect=AssertionError("api call")), \
                mock.patch.object(head_tier, "_runs_at_api", return_value=runs) as api:
            self.assertTrue(head_tier.same_patch_facts(event)["same_patch_green"])
            self.assertEqual(api.call_count, 1)
        event["pull_request"]["head"]["sha"] = self.other
        with mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "manaflow-ai/cmux"}), \
                mock.patch.object(head_tier, "_runs_at_api", side_effect=AssertionError("runs read")):
            self.assertFalse(head_tier.same_patch_facts(event)["same_patch_green"])  # another change: no runs read


class CachedFactTests(unittest.TestCase):
    SHA = "b" * 40
    REPO = "manaflow-ai/cmux"

    def run_(self, status: str, conclusion: str | None, name: str = "CI") -> dict:
        return {"id": 1, "name": name, "path": ".github/workflows/ci.yml", "status": status, "conclusion": conclusion,
                "run_number": 1}

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        patcher = mock.patch.dict(os.environ, {head_tier.FACT_DIR_VAR: self.tmp.name})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_a_settled_fact_is_read_once_and_decides_as_a_fresh_read_does(self) -> None:
        cases = {
            "green": ([self.run_("completed", "success")], True),
            "red": ([self.run_("completed", "failure")], False),
        }
        for name, (runs, green) in cases.items():
            with self.subTest(name), mock.patch.object(head_tier, "_runs_at_api", return_value=runs) as api:
                sha = ("c" if green else "d") * 40
                fresh = head_tier.green_previous(runs)
                first = head_tier.runs_at(self.REPO, sha, "t")
                second = head_tier.runs_at(self.REPO, sha, "t")
                self.assertEqual(api.call_count, 1)
                self.assertEqual(head_tier.green_previous(first), fresh)
                self.assertEqual(head_tier.green_previous(second), fresh)
                self.assertEqual(fresh, green)

    def test_a_run_still_going_or_an_unread_answer_is_asked_again(self) -> None:
        going = [self.run_("in_progress", None)]
        with mock.patch.object(head_tier, "_runs_at_api", return_value=going) as api:
            head_tier.runs_at(self.REPO, self.SHA, "t")
            head_tier.runs_at(self.REPO, self.SHA, "t")
            self.assertEqual(api.call_count, 2)
        with mock.patch.object(head_tier, "_runs_at_api", return_value=None) as api:
            self.assertIsNone(head_tier.runs_at(self.REPO, self.SHA, "t"))
            self.assertIsNone(head_tier.runs_at(self.REPO, self.SHA, "t"))
            self.assertEqual(api.call_count, 2)

    def test_the_land_status_is_stored_only_once_it_is_settled(self) -> None:
        for index, (state, calls) in enumerate((("success", 1), ("failure", 1), ("pending", 2), ("", 2))):
            with self.subTest(state), mock.patch.object(head_tier, "_land_status_at_api", return_value=state) as api:
                sha = str(index).rjust(40, "e")
                self.assertEqual(head_tier.land_status_at(self.REPO, sha, "t"), state)
                self.assertEqual(head_tier.land_status_at(self.REPO, sha, "t"), state)
                self.assertEqual(api.call_count, calls)

    def test_statuses_and_checks_keep_head_green_before_the_same(self) -> None:
        checks = [{"status": "completed", "conclusion": "success", "name": "x", "completed_at": "2026-12-10T10:00:00Z",
                   "started_at": "2026-12-10T09:59:00Z"}]
        statuses = [{"context": head_tier.LAND_STATUS, "state": "success", "updated_at": "2026-12-10T10:00:00Z",
                     "created_at": "2026-12-10T10:00:00Z"}]
        cutoff = head_tier._epoch("2026-12-10T11:00:00Z")
        want = head_tier.head_green_before(checks, statuses, cutoff)
        with mock.patch.object(head_tier, "_checks_at_api", return_value=checks) as c, \
                mock.patch.object(head_tier, "_statuses_at_api", return_value=statuses) as s:
            for _ in range(2):
                got = head_tier.head_green_before(head_tier.checks_at(self.REPO, self.SHA, "t"),
                                                  head_tier.statuses_at(self.REPO, self.SHA, "t"), cutoff)
                self.assertEqual(got, want)
            self.assertEqual((c.call_count, s.call_count), (1, 1))

    def test_no_fact_folder_reads_every_time(self) -> None:
        with mock.patch.dict(os.environ, {head_tier.FACT_DIR_VAR: ""}), \
                mock.patch.object(head_tier, "_runs_at_api", return_value=[self.run_("completed", "success")]) as api:
            head_tier.runs_at(self.REPO, self.SHA, "t")
            head_tier.runs_at(self.REPO, self.SHA, "t")
            self.assertEqual(api.call_count, 2)


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        text = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
        start = text.index("\n  changes:")
        end = re.search(r"\n  [\w-]+:\n(?:    (?:name|needs|if|runs-on|timeout-minutes|steps):)", text[start + 5:])
        self.changes = text[start:start + 5 + end.start()] if end else text[start:]

    def test_the_changes_job_makes_no_direct_api_calls(self) -> None:
        for pattern in (r"\bgh api\b", r"api\.github\.com", r"actions/github-script", r"\bgh pr (view|list)\b"):
            self.assertIsNone(re.search(pattern, self.changes), pattern)

    def test_the_tier_step_keeps_the_facts_folder_between_jobs(self) -> None:
        self.assertIn("HEAD_TIER_FACT_DIR", self.changes)
        self.assertRegex(self.changes, r"uses: actions/cache@[0-9a-f]{40}[^\n]*\n(?:[^\n]*\n){0,8}?\s+path: [^\n]*head-tier-facts")
        self.assertLess(self.changes.index("head-tier-facts"), self.changes.index("id: tier"))


if __name__ == "__main__":
    unittest.main()
