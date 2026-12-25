#!/usr/bin/env python3
"""scripts/cmux-next/safe_storage_keys.py refuses every nightly that could drop saved cookies or passwords, and only those.

Each case commits the three files the check reads (scripts/cmux-next/safe-storage-keys.json,
scripts/cmux-next/cef-manifest.json, Resources/Info.plist) to a throwaway git repo as a live nightly and a candidate,
then runs the check. The `nightly` cases run the step as nightly.yml decide does: the live commit from a feed file
(else PUBLISHED_SHA), a blobless fetch from the repo's origin, then the check; each way it cannot tell fails. The
repo's own key list and the nightly that is live as this test was written are covered too.
Run: python3 tests/test_cmux_next_safe_storage_keys.py
"""

from __future__ import annotations

import json
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/safe_storage_keys.py"
KEYS = ROOT / "scripts/cmux-next/safe-storage-keys.json"

V10 = {"tag": "v10", "salt": "saltysalt"}
V11 = {"tag": "v11", "salt": "pepper"}
V12 = {"tag": "v12", "salt": "chili"}
PLIST_SET = "$(PRODUCT_BUNDLE_IDENTIFIER)/Chromium"


def plist(product_dir_name: str | None) -> str:
    entry = f"<key>CrProductDirName</key><string>{product_dir_name}</string>" if product_dir_name else ""
    return ('<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
            '"http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>'
            f"<key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>{entry}</dict></plist>")


class Repo:
    def __init__(self, path: Path) -> None:
        self.path = path
        path.mkdir(parents=True, exist_ok=True)
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "test")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.path), *args], check=True, capture_output=True,
                              text=True).stdout.strip()

    def build(self, chromium: str = "159.0.8154.59", product_dir_name: str | None = PLIST_SET,
              keys: list[dict] | None = None, shipped: str = "v10", verified: int | None = None) -> str:
        """Commits one build's files; keys=None is a build from before the key list."""
        files = {
            "scripts/cmux-next/cef-manifest.json": json.dumps({"chromium": chromium}),
            "Resources/Info.plist": plist(product_dir_name),
        }
        key_file = self.path / "scripts/cmux-next/safe-storage-keys.json"
        if keys is not None:
            major = int(chromium.split(".")[0]) if verified is None else verified
            files["scripts/cmux-next/safe-storage-keys.json"] = json.dumps(
                {"verified_chromium_major": major, "keys": keys, "shipped_key": shipped})
        elif key_file.exists():
            key_file.unlink()
        for name, text in files.items():
            target = self.path / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "build")
        return self.git("rev-parse", "HEAD")

    def check(self, head: str, live: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "check", "--head", head, "--live", live,
                               "--repo", str(self.path)], capture_output=True, text=True)

    def nightly(self, **env: str) -> subprocess.CompletedProcess:
        """The decide step, with the repo itself as its origin (a blobless fetch needs uploadpack.allowFilter)."""
        self.git("config", "uploadpack.allowFilter", "true")
        self.git("config", "uploadpack.allowAnySHA1InWant", "true")
        if "origin" not in self.git("remote").split():
            self.git("remote", "add", "origin", str(self.path))
        clean = {key: value for key, value in os.environ.items()
                 if key not in {"HEAD_SHA", "PUBLISHED_SHA", "FEEDS", "NIGHTLY_NEXT_FEED_BASE", "GITHUB_STEP_SUMMARY"}}
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "nightly", "--repo", str(self.path)],
                              capture_output=True, text=True, env={**clean, **env})


def feed(folder: Path, source: str) -> Path:
    """An appcast whose newest item names SOURCE as its cmux:sourceCommit."""
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "appcast-arm64.xml").write_text(
        '<?xml version="1.0"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
        'xmlns:cmux="https://cmux.com/xml-namespaces/cmux"><channel>'
        '<item><sparkle:version>100</sparkle:version><cmux:sourceCommit>' + "0" * 40 + '</cmux:sourceCommit></item>'
        f'<item><sparkle:version>200</sparkle:version><cmux:sourceCommit>{source}</cmux:sourceCommit></item>'
        '</channel></rss>', encoding="utf-8")
    return folder


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class SafeStorageKeyCheckTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is SafeStorageKeyCheckTests:
            _ensure_fork_pool()

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))

    def tearDown(self) -> None:
        if not hasattr(self, "tmp"):
            return
        self.tmp.cleanup()

    def assertKept(self, head: str, live: str) -> None:
        result = self.repo.check(head, live)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Kept:", result.stdout)

    def assertRefused(self, head: str, live: str, *reasons: str) -> None:
        result = self.repo.check(head, live)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error title=This nightly could drop saved cookies or passwords::", result.stdout)
        for reason in reasons:
            self.assertIn(reason, result.stdout)

    @_fork_case("SafeStorageKeyCheckTests")
    def test_the_first_guarded_nightly_after_todays_live_one_is_kept(self) -> None:
        # Live today: Chromium 159 with CrProductDirName set, no key list, so it reads and writes v10 only.
        live = self.repo.build(keys=None)
        head = self.repo.build(keys=[V10, V11])
        self.assertKept(head, live)

    @_fork_case("SafeStorageKeyCheckTests")
    def test_a_nightly_that_keeps_the_same_keys_is_kept(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10, V11])
        self.assertKept(head, live)

    @_fork_case("SafeStorageKeyCheckTests")
    def test_going_back_to_a_cef_159_build_without_crproductdirname_is_refused(self) -> None:
        # #75865's builds used v11 and could not read v10: an update from one of them is kept (the guarded build
        # knows v11), but this build's v10 data would be lost going back to it.
        live = self.repo.build(product_dir_name=None, keys=None)
        head = self.repo.build(keys=[V10, V11])
        self.assertRefused(head, live, "rollback:", "uses v10")

    @_fork_case("SafeStorageKeyCheckTests")
    def test_a_new_key_its_chromium_uses_at_once_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(chromium="160.0.1.0", keys=[V10, V11, V12], shipped="v12")
        self.assertRefused(head, live, "rollback:", "uses v12", "first")

    @_fork_case("SafeStorageKeyCheckTests")
    def test_a_new_key_shipped_in_two_nightlies_is_kept(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        learns = self.repo.build(keys=[V10, V11, V12])  # knows v12, its Chromium still uses v10
        self.assertKept(learns, live)
        uses = self.repo.build(chromium="160.0.1.0", keys=[V10, V11, V12], shipped="v12")
        self.assertKept(uses, learns)

    @_fork_case("SafeStorageKeyCheckTests")
    def test_dropping_a_key_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10])
        self.assertRefused(head, live, "update:", "under v11", "does not know that key")

    @_fork_case("SafeStorageKeyCheckTests")
    def test_changing_a_salt_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10, {"tag": "v11", "salt": "paprika"}])
        self.assertRefused(head, live, "update:", "under v11", "'paprika'")

    @_fork_case("SafeStorageKeyCheckTests")
    def test_a_chromium_roll_nobody_checked_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(chromium="160.0.1.0", keys=[V10, V11], verified=159)
        self.assertRefused(head, live, "ships Chromium 160.0.1.0", "verified_chromium_major")

    @_fork_case("SafeStorageKeyCheckTests")
    def test_losing_crproductdirname_moves_to_a_key_the_live_nightly_knows(self) -> None:
        # Chromium then uses v11; the guarded build moves everything to v11 and the live one moves it back.
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(product_dir_name=None, keys=[V10, V11])
        self.assertKept(head, live)

    @_fork_case("SafeStorageKeyCheckTests")
    def test_a_build_without_a_key_list_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=None)
        self.assertRefused(head, live, "has no scripts/cmux-next/safe-storage-keys.json")

    @_fork_case("SafeStorageKeyCheckTests")
    def test_a_commit_it_cannot_read_fails_closed(self) -> None:
        head = self.repo.build(keys=[V10, V11])
        result = self.repo.check(head, "0" * 40)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    @_fork_case("SafeStorageKeyCheckTests")
    def test_this_repo_s_key_list_is_kept_against_itself(self) -> None:
        listed = json.loads(KEYS.read_text(encoding="utf-8"))
        self.assertIn(listed["shipped_key"], {key["tag"] for key in listed["keys"]})
        live = self.repo.build(keys=None)
        head = self.repo.build(keys=listed["keys"], shipped=listed["shipped_key"],
                               verified=listed["verified_chromium_major"],
                               chromium=f"{listed['verified_chromium_major']}.0.0.0")
        self.assertKept(head, live)


class NightlyStepTests(unittest.TestCase):
    """`safe_storage_keys.py nightly`, the step nightly.yml decide runs last on nightly-next."""

    @classmethod
    def setUpClass(cls):
        if cls is NightlyStepTests:
            _ensure_fork_pool()


    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name) / "repo")
        self.feeds = Path(self.tmp.name) / "feed"
        self.summary = Path(self.tmp.name) / "summary.md"

    def tearDown(self) -> None:
        if not hasattr(self, "tmp"):
            return
        self.tmp.cleanup()

    def run_step(self, head: str, live_in_feed: str | None = None, published: str = "") -> subprocess.CompletedProcess:
        env = {"HEAD_SHA": head, "PUBLISHED_SHA": published, "FEEDS": "appcast-arm64.xml appcast-x86_64.xml",
               "GITHUB_STEP_SUMMARY": str(self.summary)}
        if live_in_feed is not None:
            env["NIGHTLY_NEXT_FEED_BASE"] = str(feed(self.feeds, live_in_feed)) + "/"
        return self.repo.nightly(**env)

    @_fork_case("NightlyStepTests")
    def test_the_live_feed_names_the_commit_people_run(self) -> None:
        # The feed's newest item is a CEF 159 build without CrProductDirName (v11 only); decide's published commit
        # would be kept. The step must compare with the feed's, and refuse.
        risky = self.repo.build(product_dir_name=None, keys=None)
        published = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10, V11])
        result = self.run_step(head, live_in_feed=risky, published=published)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("rollback:", result.stdout)
        self.assertIn(risky[:12], self.summary.read_text(encoding="utf-8"))

    @_fork_case("NightlyStepTests")
    def test_a_safe_update_builds(self) -> None:
        live = self.repo.build(keys=None)
        head = self.repo.build(keys=[V10, V11])
        result = self.run_step(head, live_in_feed=live)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Kept:", self.summary.read_text(encoding="utf-8"))

    @_fork_case("NightlyStepTests")
    def test_an_unreadable_feed_falls_back_to_the_published_commit(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10])
        env = {"HEAD_SHA": head, "PUBLISHED_SHA": live, "FEEDS": "appcast-arm64.xml",
               "NIGHTLY_NEXT_FEED_BASE": str(self.feeds / "missing")}
        result = self.repo.nightly(**env)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("could not read the live feed's commit", result.stdout)
        self.assertIn("update:", result.stdout)

    @_fork_case("NightlyStepTests")
    def test_it_fails_closed_when_it_cannot_tell(self) -> None:
        head = self.repo.build(keys=[V10, V11])
        for env, says in (
            ({"HEAD_SHA": ""}, "decide named no commit to build"),
            ({"HEAD_SHA": head, "FEEDS": "appcast-arm64.xml", "NIGHTLY_NEXT_FEED_BASE": str(self.feeds / "missing")},
             "cannot tell which nightly people run now"),
            ({"HEAD_SHA": head, "PUBLISHED_SHA": "1" * 40, "SAFE_STORAGE_FETCH_TRIES": "1"}, "could not fetch"),
        ):
            with self.subTest(says=says):
                result = self.repo.nightly(**env)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(says, result.stdout)


_FORK_CLASSES.update({"SafeStorageKeyCheckTests": SafeStorageKeyCheckTests, "NightlyStepTests": NightlyStepTests})


if __name__ == "__main__":
    unittest.main()
