#!/usr/bin/env python3
"""Detector: the timer's publish of ci-infra/stable scans with the same public baseline as the pull request.

2026-12-09: cmux-guards.yml's public-scan job (pull request), cmux-stable.yml and `publish_stable.py move` pass public
cmux as --public, so a line cmux already carries is excused; publish_stable.py's timer pass scanned with none, so
side_lane_placement.py's lines passed #3504's scan and then held ci-infra/stable (7 hits at 8f66ede9d15e). This fails
when the timer pass stops handing the scan cmux's copy, or the copy stops being feat-cmux-next's scripts/ci and tests.
"""
import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import publish_stable  # noqa: E402


def git(repo, *args):
    return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "user.name=t",
                           "-c", "user.email=t@example.invalid", "-C", str(repo), *args],
                          capture_output=True, text=True, check=True).stdout.strip()


class Baseline(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def mirror(self):
        work = self.root / "work"
        work.mkdir()
        git(work, "init", "-q", "-b", "feat-cmux-next")
        for rel, text in (("scripts/ci/a.py", "HOST = 'box-7'\n"), ("tests/t.py", "x = 1\n"), ("Sources/s.swift", "\n")):
            (work / rel).parent.mkdir(parents=True, exist_ok=True)
            (work / rel).write_text(text)
        git(work, "add", "-A")
        git(work, "commit", "-qm", "c")
        cache = self.root / "cache"
        cache.mkdir()
        subprocess.run(["git", "clone", "-q", "--bare", str(work), str(cache / "cmux")], check=True)
        git(cache / "cmux", "update-ref", "refs/remotes/origin/feat-cmux-next", "refs/heads/feat-cmux-next")
        return cache

    def test_the_copy_is_feat_cmux_next_scripts_ci_and_tests(self):
        cache = self.mirror()
        dest = self.root / "pub"
        dest.mkdir()
        self.assertEqual(publish_stable.public_copy(cache, dest), dest)
        self.assertEqual((dest / "scripts/ci/a.py").read_text(), "HOST = 'box-7'\n")
        self.assertTrue((dest / "tests/t.py").is_file())
        self.assertFalse((dest / "Sources").exists())

    def test_no_mirror_no_baseline(self):
        self.assertIsNone(publish_stable.public_copy(self.root / "none", self.root))

    def test_the_timer_pass_hands_the_scan_cmux_copy(self):
        cache = self.mirror()
        seen = []

        def hits(repo, sha, public=None, counts=None):
            seen.append(public and (public / "scripts/ci/a.py").read_text())
            counts["excused"] = 1
            return ["scripts/ci/b.py:1: fleet host 'box-8'"]

        def fake_git(repo, *args, **kwargs):
            return "f" * 40 if args[:1] == ("rev-parse",) else ""

        scan = type(sys)("public_scan")
        scan.hits = hits
        err = io.StringIO()
        with patch.dict(sys.modules, public_scan=scan), patch.object(publish_stable, "git", fake_git), \
                patch.object(publish_stable, "build_tree", return_value="t" * 40), \
                redirect_stdout(io.StringIO()), redirect_stderr(err):
            rc = publish_stable.main(["--cache", str(cache), "--dry-run"])
        self.assertEqual(rc, 1)
        self.assertEqual(seen, ["HOST = 'box-7'\n"])
        self.assertIn("(1 excused: already public in cmux)", err.getvalue())

    def test_the_publish_refreshes_its_baseline_from_cmux(self):
        # 2026-12-11: the retired pin_bump.py no longer fetched the mirror, so a line cmux made public after the last
        # fetch stayed a hit and held ci-infra/stable (39 hits at 1a4dc90a0547). The scan must see cmux's current copy.
        cache = self.mirror()
        work = self.root / "work"
        (work / "scripts/ci/a.py").write_text("HOST = 'box-9'\n")
        git(work, "commit", "-qam", "cmux made a new line public")
        seen = []

        def hits(repo, sha, public=None, counts=None):
            seen.append(public and (public / "scripts/ci/a.py").read_text())
            return []

        def fake_git(repo, *args, **kwargs):
            return "f" * 40 if args[:1] == ("rev-parse",) else ""

        scan = type(sys)("public_scan")
        scan.hits = hits
        with patch.dict(sys.modules, public_scan=scan), patch.object(publish_stable, "git", fake_git), \
                patch.object(publish_stable, "build_tree", lambda repo, sha: "t" * 40), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            publish_stable.main(["--cache", str(cache), "--dry-run"])
        self.assertEqual(seen, ["HOST = 'box-9'\n"])

    def test_exact_fresh_publication_tree_skips_baseline_and_scan(self):
        cache = self.root / "cache"
        (cache / "cmux-infra" / "objects").mkdir(parents=True)
        calls = []

        def fake_git(repo, *args, **kwargs):
            calls.append(args)
            return "f" * 40 if args[0] == "rev-parse" else ""

        scan = type(sys)("public_scan")
        with patch.dict(sys.modules, public_scan=scan), patch.object(publish_stable, "git", fake_git), \
                patch.object(publish_stable, "build_tree", return_value="f" * 40), \
                patch.object(publish_stable, "refresh_public_mirror") as refresh, \
                patch.object(publish_stable, "public_copy") as copy, redirect_stdout(io.StringIO()):
            self.assertEqual(publish_stable.main(["--cache", str(cache)]), 0)
        refresh.assert_not_called()
        copy.assert_not_called()
        self.assertEqual(sum(c[0] == "fetch" for c in calls), 2)
        self.assertFalse(any(c[0] in ("commit-tree", "push") for c in calls))

    def test_failed_public_ref_fetch_cannot_skip_the_scan(self):
        cache = self.root / "cache"
        (cache / "cmux-infra" / "objects").mkdir(parents=True)
        calls = []

        def fake_git(repo, *args, **kwargs):
            calls.append(args)
            if args[0] == "fetch" and args[-1].startswith("+refs/heads/ci-infra/stable:"):
                raise SystemExit("fetch failed")
            return "f" * 40 if args[0] == "rev-parse" else ""

        scan = type(sys)("public_scan")
        scan.hits = lambda *args: ["scripts/ci/example.py:1: synthetic refusal"]
        with patch.dict(sys.modules, public_scan=scan), patch.object(publish_stable, "git", fake_git), \
                patch.object(publish_stable, "build_tree", return_value="f" * 40), \
                patch.object(publish_stable, "refresh_public_mirror", return_value="") as refresh, \
                patch.object(publish_stable, "public_copy", return_value=None), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(publish_stable.main(["--cache", str(cache)]), 1)
        refresh.assert_called_once()
        self.assertFalse(any(c[0] in ("commit-tree", "push") for c in calls))

    def test_a_missing_mirror_is_cloned_and_a_failed_fetch_keeps_the_old_one(self):
        work = self.root / "src"
        work.mkdir()
        git(work, "init", "-q", "-b", "feat-cmux-next")
        for rel, text in (("scripts/ci/a.py", "y = 1\n"), ("tests/t.py", "x = 2\n")):
            (work / rel).parent.mkdir(parents=True, exist_ok=True)
            (work / rel).write_text(text)
        git(work, "add", "-A")
        git(work, "commit", "-qm", "c")
        cache = self.root / "fresh"
        self.assertEqual(publish_stable.refresh_public_mirror(cache, url=f"file://{work}"), "")
        dest = self.root / "pub2"
        dest.mkdir()
        self.assertEqual(publish_stable.public_copy(cache, dest), dest)
        self.assertEqual((dest / "tests/t.py").read_text(), "x = 2\n")
        why = publish_stable.refresh_public_mirror(cache, url=f"file://{self.root / 'gone'}")
        self.assertIn("fetch", why)
        self.assertEqual(publish_stable.public_copy(cache, self.root), self.root)

    def test_a_mirror_git_cannot_open_is_cloned_again(self):
        # 2026-12-13: the mirror kept objects/ but lost HEAD and config, so every pass scanned with no baseline.
        work = self.root / "src"
        work.mkdir()
        git(work, "init", "-q", "-b", "feat-cmux-next")
        for rel in ("scripts/ci/a.py", "tests/t.py"):
            (work / rel).parent.mkdir(parents=True, exist_ok=True)
            (work / rel).write_text("x = 3\n")
        git(work, "add", "-A")
        git(work, "commit", "-qm", "c")
        cache = self.root / "broken"
        self.assertEqual(publish_stable.refresh_public_mirror(cache, url=f"file://{work}"), "")
        (cache / "cmux" / "HEAD").unlink()
        (cache / "cmux" / "config").unlink()
        self.assertFalse(publish_stable.usable_mirror(cache / "cmux"))
        self.assertEqual(publish_stable.refresh_public_mirror(cache, url=f"file://{work}"), "")
        self.assertTrue(publish_stable.usable_mirror(cache / "cmux"))
        dest = self.root / "pub3"
        dest.mkdir()
        self.assertEqual(publish_stable.public_copy(cache, dest), dest)
        self.assertEqual((dest / "tests/t.py").read_text(), "x = 3\n")


if __name__ == "__main__":
    unittest.main()
