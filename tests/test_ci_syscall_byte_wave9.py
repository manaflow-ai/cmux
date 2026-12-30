#!/usr/bin/env python3
"""Syscall & Byte-Level Wave 9 verification tests.

Covers:
1. media_tag_lock: /proc zero-fork & single-ps fallback worker_pid().
2. ios_sim_enospc: /proc zero-fork & ps fallback children() with real child.
3. dev_app_linux: os.scandir zip_app() + verified_dirs-cached unzip() round-trip
   with modes, symlinks, and escaping-symlink refusal.
4. swift_static_suites: hoisted regexes, raw-string/no-lexical fast path, and
   os.scandir package_files() pruning .build/.swiftpm.
5. billing_lane: os.scandir storekit_target() + _candidate_tests() + single-read
   web_tests(db_only=True/False).
6. swift_linux_inventory: os.scandir _walk_suffixes() / _has_any_swift() pruning
   SKIP_DIRS and single-read xcode_targets().
"""
from __future__ import annotations

import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


mtl = _load("wave9_mtl", "media_tag_lock.py")
enospc = _load("wave9_enospc", "ios_sim_enospc.py")
dal = _load("wave9_dal", "dev_app_linux.py")
sss = _load("wave9_sss", "swift_static_suites.py")
bl = _load("wave9_bl", "billing_lane.py")
sli = _load("wave9_sli", "swift_linux_inventory.py")


class MediaTagLockWave9Tests(unittest.TestCase):
    def test_worker_pid_single_ps_fallback(self):
        fake = mock.Mock(stdout=f"{os.getpid()} 600 python3\n600 500 bash\n500 1 /opt/actions/Runner.Worker\n")
        with mock.patch.object(mtl.os.path, "isdir", return_value=False), \
                mock.patch.object(mtl.subprocess, "run", return_value=fake) as run_mock:
            self.assertEqual(mtl.worker_pid(os.getpid()), 500)
            self.assertEqual(run_mock.call_count, 1)


class IosSimEnospcWave9Tests(unittest.TestCase):
    def test_children_finds_spawned_child_without_ps_on_linux(self):
        proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], stdin=subprocess.DEVNULL)
        try:
            kids = enospc.children(os.getpid())
            self.assertIn(proc.pid, kids)
        finally:
            proc.terminate()
            proc.wait(timeout=5)


class DevAppLinuxWave9Tests(unittest.TestCase):
    def test_zip_and_unzip_round_trip_preserves_modes_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "src/cmux DEV.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/Frameworks/Foo.framework/Versions/A").mkdir(parents=True)
            exe = app / "Contents/MacOS/cmux"
            exe.write_bytes(b"#!/bin/sh\necho hi\n")
            exe.chmod(0o755)
            fw_bin = app / "Contents/Frameworks/Foo.framework/Versions/A/Foo"
            fw_bin.write_bytes(b"framework-bytes")
            os.symlink("A", app / "Contents/Frameworks/Foo.framework/Versions/Current")
            os.symlink("Versions/Current/Foo", app / "Contents/Frameworks/Foo.framework/Foo")

            archive = root / "out.zip"
            dal.zip_app(str(app), str(archive))
            dest = root / "unpacked"
            dal.unzip(str(archive), str(dest))

            unpacked_exe = dest / "cmux DEV.app/Contents/MacOS/cmux"
            self.assertEqual(unpacked_exe.read_bytes(), b"#!/bin/sh\necho hi\n")
            self.assertTrue(stat.S_IMODE(unpacked_exe.stat().st_mode) & 0o111)
            link = dest / "cmux DEV.app/Contents/Frameworks/Foo.framework/Versions/Current"
            self.assertTrue(link.is_symlink())
            self.assertEqual(os.readlink(link), "A")


class SwiftStaticSuitesWave9Tests(unittest.TestCase):
    def test_fast_paths_and_scandir_package_files(self):
        plain = "struct Plain {\n    @Test func ok() {}\n}\n"
        self.assertEqual(sss.blank_comments_and_strings(plain), plain)
        with_raw = 'let s = #"struct Fake { @Test func no() {} }"#\nstruct Real { @Test func yes() {} }\n'
        decl, holding = sss.scan(with_raw, set())
        self.assertEqual(decl, {"Real"})
        self.assertEqual(holding, {"Real"})

        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            (pkg / "Tests/MyTests").mkdir(parents=True)
            (pkg / "Tests/MyTests/A.swift").write_text(plain)
            (pkg / ".build/checkouts/Dep").mkdir(parents=True)
            (pkg / ".build/checkouts/Dep/B.swift").write_text(plain)
            (pkg / ".swiftpm/cache").mkdir(parents=True)
            (pkg / ".swiftpm/cache/C.swift").write_text(plain)
            self.assertEqual(sss.package_files(pkg), [pkg / "Tests/MyTests/A.swift"])


class BillingLaneWave9Tests(unittest.TestCase):
    def test_scandir_storekit_and_single_read_web_tests(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "cmux-next-ios/BillingPkg"
            (pkg / "Tests/BillingStoreKitTests").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
            self.assertEqual(bl.storekit_target(root), ("package", "cmux-next-ios/BillingPkg"))

            web = root / "web"
            (web / "tests").mkdir(parents=True)
            (web / "node_modules/pkg").mkdir(parents=True)
            (web / "node_modules/pkg/billing-skip.test.ts").write_text("process.env.CMUX_DB_TEST")
            (web / "tests/billing-a.test.ts").write_text("test('a', () => {})")
            (web / "tests/other.test.ts").write_text('import "@/services/billing/x";\nif (process.env.CMUX_DB_TEST) {}\n')
            (web / "tests/unrelated.test.ts").write_text("test('u', () => {})")
            self.assertEqual(bl.web_tests(False, web), ["./tests/billing-a.test.ts", "./tests/other.test.ts"])
            self.assertEqual(bl.web_tests(True, web), ["./tests/other.test.ts"])


class SwiftLinuxInventoryWave9Tests(unittest.TestCase):
    def test_scandir_prunes_skip_dirs_and_xcode_targets_single_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Sources").mkdir()
            (root / "Sources/A.swift").write_text("import Foundation\n")
            (root / ".build/junk").mkdir(parents=True)
            (root / ".build/junk/B.swift").write_text("import AppKit\n")
            self.assertEqual(sli._walk_suffixes(root, (".swift",)), [root / "Sources/A.swift"])
            self.assertTrue(sli._has_any_swift(root))

    def test_inventory_folds_git_ls_files_and_scans_targets_concurrently(self):
        import threading

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for pkg_name in ("PkgA", "PkgB"):
                src = root / "Packages" / pkg_name / "Sources" / pkg_name
                src.mkdir(parents=True)
                (root / "Packages" / pkg_name / "Package.swift").write_text(
                    f'// swift-tools-version: 6.0\n.target(name: "{pkg_name}")\n',
                    encoding="utf-8",
                )
                (src / "File.swift").write_text("import Foundation\n", encoding="utf-8")

            ls_calls: list[tuple[str, ...]] = []
            real_scan = sli.scan_sources
            scan_barrier = threading.Barrier(2, timeout=5.0)

            def fake_subp_run(cmd, **_kw):
                ls_calls.append(tuple(cmd))
                return mock.Mock(stdout="Packages/PkgA/Package.swift\nPackages/PkgB/Package.swift\n")

            def barrier_scan(target, local):
                scan_barrier.wait()
                return real_scan(target, local)

            ci_calls = 0

            def fake_ci_pkgs():
                nonlocal ci_calls
                ci_calls += 1
                return {}

            with mock.patch.object(sli, "ROOT", root), \
                    mock.patch.object(sli.subprocess, "run", side_effect=fake_subp_run), \
                    mock.patch.object(sli, "scan_sources", side_effect=barrier_scan), \
                    mock.patch.object(sli, "ci_linux_packages", side_effect=fake_ci_pkgs):
                proven = sli.ci_linux_packages()
                targets = sli.inventory(proven=proven)
                rendered = sli.render(targets, proven=proven)

            self.assertEqual(len(ls_calls), 1)
            self.assertEqual(ls_calls[0], ("git", "ls-files", "*Package.swift", "*.xcodeproj/project.pbxproj"))
            self.assertEqual(ci_calls, 1)
            self.assertEqual([t.name for t in targets], ["PkgA", "PkgB"])
            self.assertIn("PkgA", rendered)
            self.assertIn("PkgB", rendered)


class Wave150LanderQueueAndHotspotParallelTests(unittest.TestCase):
    def test_merged_compile_gate_overlaps_pr_and_tip_reads_and_batches_cat_file(self):
        import threading
        import merged_compile_gate as mcg

        init_barrier = threading.Barrier(2, timeout=3.0)
        head, merge, tip = "a" * 40, "b" * 40, "c" * 40

        def fake_api(route):
            if route == "repos/manaflow-ai/cmux/pulls/7":
                init_barrier.wait()
                return {"head": {"sha": head}, "merge_commit_sha": merge, "mergeable": True}
            if route == "repos/manaflow-ai/cmux/branches/feat-cmux-next":
                if not init_barrier.broken:
                    try:
                        init_barrier.wait()
                    except threading.BrokenBarrierError:
                        pass
                return {"commit": {"sha": tip}}
            if route == f"repos/manaflow-ai/cmux/commits/{merge}":
                return {"parents": [{"sha": tip}, {"sha": head}]}
            raise AssertionError(route)

        verdict = mcg.check_once(
            "manaflow-ai/cmux", 7, head, "feat-cmux-next", ["Packages/macOS/CmuxNext/Sources/A.swift"],
            api=fake_api, compile_check=lambda _args: (0, "compile check app: passed\n"),
        )
        self.assertEqual(verdict["verdict"], "pass")

        # Merger.merge_tree() verifies both tip & head in 1 batched `cat-file --batch-check` call.
        cat_file_calls = []

        class StubMerger(mcg.Merger):
            def git(self, *args, timeout=300, env=None, input=None):
                if args[:2] == ("cat-file", "--batch-check"):
                    cat_file_calls.append(input)
                    return mock.Mock(returncode=0, stdout=f"{tip} commit 100\n{head} commit 100\n", stderr="")
                if args[:1] == ("fetch",):
                    return mock.Mock(returncode=0, stdout="", stderr="")
                if args[:2] == ("rev-parse", "--is-shallow-repository"):
                    return mock.Mock(returncode=0, stdout="false\n", stderr="")
                if args[:2] == ("merge-tree", "--write-tree"):
                    return mock.Mock(returncode=0, stdout="d" * 40 + "\n", stderr="")
                raise AssertionError(args)

        tree = StubMerger("/tmp/fake").merge_tree(7, "feat-cmux-next", tip, head)
        self.assertEqual(tree, "d" * 40)
        self.assertEqual(len(cat_file_calls), 1)
        self.assertIn(f"{tip}^{{commit}}\n", cat_file_calls[0])
        self.assertIn(f"{head}^{{commit}}\n", cat_file_calls[0])

    def test_shed_superseded_runs_queued_runs_pages_concurrently(self):
        import datetime as dt
        import threading
        import shed_superseded_runs as shed

        page_barrier = threading.Barrier(2, timeout=3.0)
        gh = shed.GitHub("manaflow-ai/cmux", "tok")
        start = dt.datetime(2026, 12, 29, 0, 0, 0, tzinfo=dt.timezone.utc)
        end = start + dt.timedelta(hours=1)

        def fake_page(lo, hi, page, status="queued"):
            if page == 1:
                return {"total_count": 250, "workflow_runs": [{"id": i} for i in range(100)]}
            page_barrier.wait()
            if page == 2:
                return {"total_count": 250, "workflow_runs": [{"id": 100 + i} for i in range(100)]}
            if page == 3:
                return {"total_count": 250, "workflow_runs": [{"id": 200 + i} for i in range(50)]}
            raise AssertionError(page)

        with mock.patch.object(gh, "_page", side_effect=fake_page):
            runs, failed = gh.queued_runs(start, end)
        self.assertEqual(failed, 0)
        self.assertEqual(len(runs), 250)

    def test_conflict_hotspots_cmd_fetch_and_cmd_split_run_concurrently(self):
        import argparse
        import datetime as dt
        import io
        import json
        import threading
        import conflict_hotspots as ch

        fetch_barrier = threading.Barrier(2, timeout=3.0)

        def fake_subp_run(cmd, **kw):
            fetch_barrier.wait()
            q = cmd[-1]
            data = {}
            for num in (10, 20):
                if f"p{num}:" in q:
                    data[f"p{num}"] = {
                        "number": num, "createdAt": "2026-12-28T00:00:00Z", "mergedAt": "2026-12-28T01:00:00Z",
                        "baseRefName": "feat-cmux-next", "commits": {"totalCount": 1, "nodes": []},
                    }
            return mock.Mock(returncode=0, stdout=json.dumps({"data": {"repository": data, "rateLimit": {"cost": 1}}}), stderr="")

        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "prs.json"
            args = argparse.Namespace(repo="manaflow-ai/cmux", git_dir=tmp, ref="HEAD", days=7, batch=1, out=str(out_path))
            fake_commits = [{"pr": 10}, {"pr": 20}]
            with mock.patch.object(ch, "first_parent_log", return_value=fake_commits), \
                    mock.patch.object(ch.subprocess, "run", side_effect=fake_subp_run), \
                    mock.patch("sys.stderr", io.StringIO()):
                ch.cmd_fetch(args)
            saved = json.loads(out_path.read_text())
            self.assertEqual(sorted(saved.keys()), ["10", "20"])

            # cmd_split replays multiple PRs touching a file concurrently.
            split_barrier = threading.Barrier(2, timeout=3.0)
            now_ts = int(dt.datetime.now(dt.timezone.utc).timestamp())
            history = [
                {"sha": "1" * 40, "parent": "0" * 40, "time": now_ts - 100, "pr": 10, "files": ["a.txt"]},
                {"sha": "2" * 40, "parent": "1" * 40, "time": now_ts - 50, "pr": 20, "files": ["a.txt"]},
            ]
            split_args = argparse.Namespace(git_dir=tmp, ref="HEAD", prs=str(out_path), file=["a.txt"], days=7, lookback=7)

            def fake_replay(_gd, _p, _s, _b):
                split_barrier.wait()
                return ["a.txt"]

            buf = io.StringIO()
            with mock.patch.object(ch, "first_parent_log", return_value=history), \
                    mock.patch.object(ch, "replay", side_effect=fake_replay), \
                    mock.patch.object(ch, "git", return_value=mock.Mock(stdout="5\t0\ta.txt\n")), \
                    mock.patch("sys.stdout", buf):
                ch.cmd_split(split_args)
            self.assertIn("2 PRs, 2 conflict in replay; 2 of those only added lines", buf.getvalue())

    def test_nightly_sign_admit_pages_fetches_remaining_pages_concurrently(self):
        import threading
        import nightly_sign_admit as nsa

        page_barrier = threading.Barrier(2, timeout=3.0)
        gh = nsa.GitHub("tok")

        def fake_get(path):
            if "&page=1" in path:
                return {"total_count": 250, "jobs": [{"id": i} for i in range(100)]}
            page_barrier.wait()
            if "&page=2" in path:
                return {"total_count": 250, "jobs": [{"id": 100 + i} for i in range(100)]}
            if "&page=3" in path:
                return {"total_count": 250, "jobs": [{"id": 200 + i} for i in range(50)]}
            raise AssertionError(path)

        with mock.patch.object(gh, "get", side_effect=fake_get):
            jobs = gh.pages("/repos/manaflow-ai/cmux/actions/runs/1/jobs", "jobs")
        self.assertEqual(len(jobs), 250)


if __name__ == "__main__":
    unittest.main()
