#!/usr/bin/env python3
"""Unit and real APFS + codesign tests for scripts/dev-build-reuse.py and housekeep superseding."""
from __future__ import annotations

import fcntl
import functools
import importlib.util
import json
import multiprocessing
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


R = _load("dev_build_reuse", "scripts/dev-build-reuse.py")
D = _load("dev_build_dedup", "scripts/dev-build-dedup.py")


def _git(repo: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env, capture_output=True, text=True, check=True, timeout=60,
    ).stdout.strip()


def _phys_offset(path: Path) -> int:
    with open(path, "rb") as fh:
        req = struct.pack("=Iqq", 0, os.fstat(fh.fileno()).st_size, 0)
        res = fcntl.fcntl(fh.fileno(), 65, req)
        return struct.unpack("=Iqq", res)[2]


def _make_manifest_bundle(
    root: Path,
    name: str,
    manifest: dict,
    *,
    payload: bytes = b"CMUX_PAYLOAD_BLOCK_" * 4096,
    compile_macho: bool = False,
) -> Path:
    app = root / name
    macos = app / "Contents/MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    exe = macos / "cmux DEV"
    if compile_macho and sys.platform == "darwin":
        src = root / f".src-{name.replace(' ', '_')}.c"
        src.write_text("int main(void) { return 0; }\n")
        subprocess.run(["cc", str(src), "-o", str(exe)], check=True, timeout=60)
        src.unlink(missing_ok=True)
    else:
        exe.write_bytes(b"#!/bin/sh\nexit 0\n")
        os.chmod(exe, 0o755)

    with open(app / "Contents/Info.plist", "wb") as fh:
        plistlib.dump({
            "CFBundleExecutable": "cmux DEV",
            "CFBundleIdentifier": f"com.cmuxterm.app.debug.{name.replace(' ', '.').lower()}",
            "CFBundleName": name[:-4] if name.endswith(".app") else name,
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CMUXCommit": manifest.get("head_sha", ""),
            "CMUXBranch": manifest.get("branch", ""),
            "CMUXBuildTime": manifest.get("built_at", ""),
        }, fh)

    res_payload = app / "Contents/Resources/payload.pak"
    res_payload.parent.mkdir(parents=True, exist_ok=True)
    res_payload.write_bytes(payload)

    mf = app / R.MANIFEST_REL_PATH
    mf.parent.mkdir(parents=True, exist_ok=True)
    mf.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    if compile_macho and sys.platform == "darwin":
        subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", "-", str(app)], check=True, capture_output=True, timeout=60)
    return app


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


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


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class DevBuildReuseAndSupersedeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is DevBuildReuseAndSupersedeTests:
            _run_cases_in_fork_pool(cls)

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = Path(tempfile.mkdtemp(prefix="cmux-reuse-supersede-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        _git(self.repo, "init", "-b", "feat-cmux-next")
        (self.repo / "main.swift").write_text("let v = 1\n")
        _git(self.repo, "add", "main.swift")
        _git(self.repo, "commit", "-m", "init (#80000)")
        self.base_sha_1 = _git(self.repo, "rev-parse", "HEAD")

        _git(self.repo, "checkout", "-b", "feat/pr-83100-fast-reuse")
        (self.repo / "reuse.swift").write_text("let reuse = true\n")
        _git(self.repo, "add", "reuse.swift")
        _git(self.repo, "commit", "-m", "feat: tree reuse (#83100)")
        self.feat_sha = _git(self.repo, "rev-parse", "HEAD")
        self.feat_tree = _git(self.repo, "rev-parse", "HEAD^{tree}")

    @_fork_case
    def test_exact_tree_reuse_matches_clean_rejects_dirty_and_apfs_clones(self) -> None:
        apps = self.tmp / "home/Applications"
        info = R.compute_checkout_dedup_key(self.repo, configuration="Debug")
        src_manifest = {
            "schema": 1,
            "branch": "feat/pr-83100-fast-reuse",
            "head_sha": self.feat_sha,
            "short_sha": self.feat_sha[:7],
            "tree_sha": self.feat_tree,
            "dirty": False,
            "dirty_fingerprint": "",
            "built_at": "2026-12-14T01:00:00Z",
            "tag": "orig",
            "configuration": "Debug",
            "dedup_key": info["dedup_key"],
            "supersede_key": "pr:83100",
        }
        big_payload = os.urandom(2 * 1024 * 1024)
        src_app = _make_manifest_bundle(
            apps, "cmux DEV orig.app", src_manifest,
            payload=big_payload, compile_macho=(sys.platform == "darwin"),
        )

        # 1. Exact clean match succeeds!
        match = R.find_reusable_build(
            self.repo, home=self.tmp / "home", configuration="Debug",
            verify_codesign=(sys.platform == "darwin"),
        )
        self.assertTrue(match.reusable, match)
        self.assertEqual(match.source_app, str(src_app))

        # 2. Different configuration misses.
        miss_cfg = R.find_reusable_build(self.repo, home=self.tmp / "home", configuration="Release", verify_codesign=False)
        self.assertFalse(miss_cfg.reusable)

        # 3. Uncommitted edit changes dirty_fingerprint -> refuses reuse!
        (self.repo / "reuse.swift").write_text("let reuse = false\n")
        miss_dirty = R.find_reusable_build(self.repo, home=self.tmp / "home", configuration="Debug", verify_codesign=False)
        self.assertFalse(miss_dirty.reusable)
        (self.repo / "reuse.swift").write_text("let reuse = true\n")

        # 4. APFS clone reuse into a new tagged destination preserves shared physical extents + valid signature!
        dest_app = apps / "cmux DEV cloned.app"
        res = R.clone_reusable_build(
            src_app, dest_app,
            tag="cloned",
            bundle_id="com.cmuxterm.app.debug.cloned",
            app_name="cmux DEV cloned",
            resign=(sys.platform == "darwin"),
            processes=[],
            check_lsof=False,
        )
        self.assertTrue(res["ok"])
        self.assertTrue(dest_app.is_dir())
        cloned_m = R.read_manifest(dest_app)
        assert cloned_m is not None
        self.assertEqual(cloned_m["reused_from"], str(src_app.resolve()))
        self.assertEqual(cloned_m["tag"], "cloned")

        if sys.platform == "darwin":
            rel = "Contents/Resources/payload.pak"
            self.assertEqual(_phys_offset(src_app / rel), _phys_offset(dest_app / rel))
            self.assertTrue(R._codesign_verify(dest_app))

        # 5. Refuses to overwrite a running destination bundle!
        live_procs = [(4242, f"{dest_app}/Contents/MacOS/cmux DEV", f"{dest_app}/Contents/MacOS/cmux DEV")]
        with self.assertRaises(RuntimeError):
            R.clone_reusable_build(src_app, dest_app, tag="cloned", processes=live_procs, check_lsof=False)

    @_fork_case
    def test_superseding_same_stream_and_merged_into_base_with_safety_guards(self) -> None:
        # Merge feature branch into feat-cmux-next so feat_sha is an ancestor of base_sha_2!
        _git(self.repo, "checkout", "feat-cmux-next")
        _git(self.repo, "merge", "--no-ff", "feat/pr-83100-fast-reuse", "-m", "Merge feat (#83100)")
        base_sha_2 = _git(self.repo, "rev-parse", "HEAD")

        home = self.tmp / "sup_home"
        apps = home / "Applications"

        # Newest base build (includes #83100 and has feat_sha as git ancestor)
        app_base_new = _make_manifest_bundle(apps, "cmux DEV base-new.app", {
            "schema": 1, "branch": "feat-cmux-next", "head_sha": base_sha_2, "short_sha": base_sha_2[:7],
            "tree_sha": "a" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T03:00:00Z", "tag": "base-new", "configuration": "Debug",
            "included_prs": [{"number": 83100, "title": "tree reuse", "sha": base_sha_2[:12], "source": "recent"}],
            "dedup_key": "aaaa:clean:debug", "supersede_key": "base:feat-cmux-next",
        })
        # Older base build -> superseded via same_stream!
        app_base_old = _make_manifest_bundle(apps, "cmux DEV base-old.app", {
            "schema": 1, "branch": "feat-cmux-next", "head_sha": self.base_sha_1, "short_sha": self.base_sha_1[:7],
            "tree_sha": "b" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T01:00:00Z", "tag": "base-old", "configuration": "Debug",
            "included_prs": [], "dedup_key": "bbbb:clean:debug", "supersede_key": "base:feat-cmux-next",
        })
        # Feature PR #83100 build -> superseded via merged_into_base (PR #83100 now in base-new)!
        app_feat_merged = _make_manifest_bundle(apps, "cmux DEV pr83100.app", {
            "schema": 1, "branch": "feat/pr-83100-fast-reuse", "head_sha": self.feat_sha, "short_sha": self.feat_sha[:7],
            "tree_sha": self.feat_tree, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T02:00:00Z", "tag": "pr83100", "configuration": "Debug",
            "active_pr": 83100,
            "included_prs": [{"number": 83100, "title": "tree reuse", "sha": self.feat_sha[:12], "source": "active"}],
            "dedup_key": "cccc:clean:debug", "supersede_key": "pr:83100",
        })
        # Running superseded build on same stream -> MUST BE SKIPPED!
        app_base_running = _make_manifest_bundle(apps, "cmux DEV base-live.app", {
            "schema": 1, "branch": "feat-cmux-next", "head_sha": self.base_sha_1, "short_sha": self.base_sha_1[:7],
            "tree_sha": "d" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T00:30:00Z", "tag": "base-live", "configuration": "Debug",
            "included_prs": [], "dedup_key": "dddd:clean:debug", "supersede_key": "base:feat-cmux-next",
        })
        # Unmerged other PR -> MUST SURVIVE!
        app_other_pr = _make_manifest_bundle(apps, "cmux DEV pr99999.app", {
            "schema": 1, "branch": "feat/pr-99999-wip", "head_sha": "e" * 40, "short_sha": "eeeeeee",
            "tree_sha": "e" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T01:30:00Z", "tag": "pr99999", "configuration": "Debug",
            "active_pr": 99999,
            "included_prs": [{"number": 99999, "title": "wip", "sha": "eeeeeeeeeeee", "source": "active"}],
            "dedup_key": "eeee:clean:debug", "supersede_key": "pr:99999",
        })
        # Warm slot -> MUST SURVIVE even if same key!
        app_warm = _make_manifest_bundle(apps, "cmux DEV warm-a.app", {
            "schema": 1, "branch": "feat-cmux-next", "head_sha": self.base_sha_1, "short_sha": self.base_sha_1[:7],
            "tree_sha": "f" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T00:10:00Z", "tag": "warm-a", "configuration": "Debug",
            "included_prs": [], "dedup_key": "ffff:clean:debug", "supersede_key": "base:feat-cmux-next",
        })

        procs = [(7777, f"{app_base_running}/Contents/MacOS/cmux DEV", f"{app_base_running}/Contents/MacOS/cmux DEV")]

        # Fail-closed when ps fails
        with mock.patch.object(R, "snapshot_running_processes", return_value=None):
            aborted = R.find_and_reap_superseded(home, repo=self.repo, apply=True, check_lsof=False)
        self.assertIsNotNone(aborted.aborted_reason)
        self.assertTrue(app_base_old.exists())

        # Apply superseding reap via housekeep() BEFORE 72h TTL expires (all bundles are brand-new mtimes)!
        hk = D.housekeep(
            home,
            apply=True,
            ttl_hours=72.0,
            keep_newest=5,
            run_dedup=False,
            reap_superseded=True,
            repo=self.repo,
            processes=procs,
            check_lsof=False,
        )
        self.assertIsNone(hk.aborted_reason)
        self.assertTrue(app_base_new.exists())
        self.assertTrue(app_base_running.exists(), "running superseded bundle must survive")
        self.assertTrue(app_other_pr.exists(), "unmerged PR bundle must survive")
        self.assertTrue(app_warm.exists(), "warm slot must survive")
        self.assertFalse(app_base_old.exists(), "same-stream superseded bundle must be reaped immediately")
        self.assertFalse(app_feat_merged.exists(), "merged-into-base PR bundle must be reaped immediately")

    @unittest.skipUnless(sys.platform == "darwin", "APFS compress mode requires macOS")
    @_fork_case
    def test_supersede_compress_mode_shrinks_idle_bundle_and_keeps_codesign(self) -> None:
        home = self.tmp / "cmp_home"
        apps = home / "Applications"
        compressible = b"CMUX_SUPERSEDED_COMPRESSIBLE_PAYLOAD_0123456789\n" * 150_000  # ~7 MiB
        app_new = _make_manifest_bundle(apps, "cmux DEV br-new.app", {
            "schema": 1, "branch": "feat/cool", "head_sha": "1" * 40, "short_sha": "1111111",
            "tree_sha": "1" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T02:00:00Z", "tag": "br-new", "configuration": "Debug",
            "dedup_key": "1111:clean:debug", "supersede_key": "branch:feat/cool",
        }, payload=compressible, compile_macho=True)
        app_old = _make_manifest_bundle(apps, "cmux DEV br-old.app", {
            "schema": 1, "branch": "feat/cool", "head_sha": "2" * 40, "short_sha": "2222222",
            "tree_sha": "2" * 40, "dirty": False, "dirty_fingerprint": "",
            "built_at": "2026-12-14T01:00:00Z", "tag": "br-old", "configuration": "Debug",
            "dedup_key": "2222:clean:debug", "supersede_key": "branch:feat/cool",
        }, payload=compressible, compile_macho=True)

        before = R._dir_allocated_bytes(app_old)
        rep = R.find_and_reap_superseded(home, apply=True, mode="compress", processes=[], check_lsof=False)
        self.assertEqual(len(rep.superseded), 1)
        self.assertEqual(rep.superseded[0].action, "compressed", rep.superseded[0])
        self.assertTrue(app_new.exists())
        self.assertTrue(app_old.exists())
        self.assertLess(R._dir_allocated_bytes(app_old), before)
        self.assertTrue(R._codesign_verify(app_old))


if __name__ == "__main__":
    unittest.main()
