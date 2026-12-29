"""The classifier's git data (a PR's changed files, a file at a ref, the object a ref names) comes from a local git
mirror the caller names (BASE_RED_EXCUSE_GIT_MIRRORS), not GitHub's GraphQL (forge-land-no-github-read, 2026-12-10:
1,431 GraphQL calls from base_red_excuse.py in 2 h of land-judge runs on one land host). What the mirror cannot answer
reads GitHub as before, with GH_QUOTA_MIRROR_MISS naming why on that call."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "octo/demo"


def git(where: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull}
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(where), *args], check=True, capture_output=True, text=True,
                          env=env).stdout.strip()


class Recorder(bre.GitHub):
    """A GitHub whose reads are recorded with the miss they carried, answering CANNED."""

    def __init__(self, canned: dict | None = None):
        self.calls, self.canned = [], canned or {}

    def run(self, args, *, repo=None):
        self.calls.append((list(args), os.environ.get(bre.MIRROR_MISS_ENV)))
        return json.dumps(self.canned)


class GitMirror(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="bre-mirror-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        work = self.tmp / "work"
        work.mkdir()
        git(work, "init", "-q", "-b", "main")
        (work / "web").mkdir()
        (work / "web" / "page.ts").write_text("old\n")
        (work / "README.md").write_text("hello\n")
        (work / "link.md").symlink_to("README.md")
        (work / "bin.dat").write_bytes(b"\x00\xff\x00")
        git(work, "add", "-A")
        git(work, "commit", "-q", "-m", "base")
        self.fork = git(work, "rev-parse", "HEAD")
        git(work, "checkout", "-q", "-b", "pr")
        (work / "web" / "page.ts").write_text("new\n")
        git(work, "mv", "README.md", "DOCS.md")
        git(work, "commit", "-q", "-am", "pr")
        self.head = git(work, "rev-parse", "HEAD")
        git(work, "checkout", "-q", "main")
        (work / "other.txt").write_text("base moved on\n")
        git(work, "add", "-A")
        git(work, "commit", "-q", "-m", "base moves")
        self.mirror = self.tmp / "demo.git"
        git(self.tmp, "clone", "-q", "--bare", str(work), str(self.mirror))
        git(self.mirror, "update-ref", "refs/remotes/origin/main", git(self.mirror, "rev-parse", "refs/heads/main"))
        git(self.mirror, "update-ref", "-d", "refs/heads/main")  # a mirror keeps GitHub's branches under origin/
        self.env = mock.patch.dict(os.environ, {bre.GIT_MIRRORS_ENV: f"other/repo=/nowhere{os.pathsep}"
                                                                      f"{REPO}={self.mirror}",
                                                "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        self.env.start()
        os.environ.pop(bre.MIRROR_MISS_ENV, None)
        bre._MIRROR_MISSES.clear()

    def tearDown(self):
        self.env.stop()

    def test_pr_paths_come_from_the_mirror_with_no_github_read(self):
        github = Recorder()
        number, paths = bre.pr_paths(REPO, "main", self.head, github)
        self.assertEqual(github.calls, [])
        # The merge base's diff: the base's own later commit (other.txt) is not the PR's; a rename lists both names.
        self.assertEqual(paths, ["DOCS.md", "README.md", "web/page.ts"])
        self.assertEqual(bre.pr_ref(number), f"the PR at {self.head[:12]}")
        self.assertEqual(bre.pr_ref(37362), "#37362")

    def test_a_head_the_mirror_lacks_reads_github_once_with_the_miss_named(self):
        github = Recorder()
        absent = "1" * 39 + "2"
        with self.assertRaises(bre.Refused):  # the canned answer lists no PR
            bre.pr_paths(REPO, "main", absent, github)
        self.assertEqual(len(github.calls), 1)
        self.assertIn("associatedPullRequests", " ".join(github.calls[0][0]))
        self.assertTrue(github.calls[0][1].startswith("mirror_miss: "), github.calls[0][1])
        self.assertIsNone(os.environ.get(bre.MIRROR_MISS_ENV))  # only on that read
        self.assertEqual(sum(bre._MIRROR_MISSES.values()), 1)

    def test_a_file_at_a_ref_comes_from_the_mirror(self):
        github = Recorder()
        self.assertEqual(github.blob(REPO, "main", "README.md"), "hello\n")
        self.assertEqual(github.blob(REPO, self.fork, "link.md"), "hello\n")  # a symlink is followed
        self.assertEqual(github.blob(REPO, self.head, "web/page.ts"), "new\n")
        self.assertIsNone(github.blob_if_present(REPO, "main", "nope.txt"))
        with self.assertRaisesRegex(bre.Refused, "binary"):
            github.blob(REPO, "main", "bin.dat")
        found, mode = github.entry(REPO, "main", "web")
        self.assertEqual((found, mode), ({}, 0o040000))
        self.assertEqual(github.named_object(REPO, self.head), {})
        self.assertEqual(github.calls, [])

    def test_a_ref_the_mirror_lacks_reads_github_with_the_miss_named(self):
        github = Recorder({"data": {"repository": {"object": None, "parent": None}}})
        self.assertIsNone(github.named_object(REPO, "no-such-branch"))
        with self.assertRaises(bre.Refused):
            github.blob(REPO, "no-such-branch", "README.md")
        self.assertEqual(len(github.calls), 2)
        self.assertTrue(all(miss and miss.startswith("mirror_miss: ") for _, miss in github.calls))

    def test_no_mirror_named_reads_github_as_before_with_no_miss(self):
        os.environ.pop(bre.GIT_MIRRORS_ENV)
        github = Recorder({"data": {"repository": {"object": {"text": "x\n", "isBinary": False,
                                                              "isTruncated": False},
                                                   "parent": {"entries": [{"name": "README.md", "mode": 0o100644}]}}}})
        self.assertEqual(github.blob(REPO, "main", "README.md"), "x\n")
        self.assertEqual([miss for _, miss in github.calls], [None])
        self.assertEqual(bre._MIRROR_MISSES, {})



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_BASE_RED_EXCUSE_GIT_MIRROR_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
