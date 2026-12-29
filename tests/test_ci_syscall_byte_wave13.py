#!/usr/bin/env python3
"""Unit tests for Wave 13 syscall & byte-level optimizations across cmux/scripts/ci/."""
from __future__ import annotations

import hashlib
import io
import os
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "cmux" / "scripts" / "ci"))

import appcast_minimum_system_version as minos_mod  # noqa: E402
import check_no_llm_in_ci as no_llm  # noqa: E402
import ci_process_tree as proc_tree  # noqa: E402
import defaults_guard  # noqa: E402
import dev_release_product_reuse as dev_reuse  # noqa: E402
import reuse_release_product as release_reuse  # noqa: E402


def _make_macho_with_minos(cputype: int, major: int, minor: int, patch: int = 0) -> bytes:
    packed = (major << 16) | (minor << 8) | patch
    lc = struct.pack("<IIIIII", 0x32, 24, 1, packed, packed, 0)
    hdr = struct.pack("<IIIIIIII", 0xFEEDFACF, cputype, 0, 2, 1, len(lc), 0, 0)
    return hdr + lc


def _make_fat_macho(slices: list[tuple[int, bytes]]) -> bytes:
    header = struct.pack(">II", 0xCAFEBABE, len(slices))
    arch_entries = bytearray()
    payload = bytearray()
    offset = 8 + 20 * len(slices)
    for cputype, blob in slices:
        arch_entries.extend(struct.pack(">IIIII", cputype, 0, offset, len(blob), 0))
        payload.extend(blob)
        offset += len(blob)
    return header + bytes(arch_entries) + bytes(payload)


class AppcastMinosMachoTests(unittest.TestCase):
    def test_executable_minos_parses_thin_and_fat_zero_fork_and_respects_mock(self):
        arm_blob = _make_macho_with_minos(0x0100000C, 14, 0, 0)
        x64_blob = _make_macho_with_minos(0x01000007, 14, 2, 1)
        fat_blob = _make_fat_macho([(0x0100000C, arm_blob), (0x01000007, x64_blob)])
        with tempfile.TemporaryDirectory() as tmp:
            thin_p = Path(tmp) / "thin"
            fat_p = Path(tmp) / "fat"
            thin_p.write_bytes(arm_blob)
            fat_p.write_bytes(fat_blob)
            self.assertEqual(minos_mod.executable_minos(thin_p), ["14.0"])
            self.assertEqual(minos_mod.executable_minos(fat_p), ["14.0", "14.2.1"])
            fake = mock.Mock(stdout="  cmd LC_BUILD_VERSION\n  minos 26.0\n")
            with mock.patch.object(minos_mod.subprocess, "run", return_value=fake) as ran:
                self.assertEqual(minos_mod.executable_minos(thin_p), ["26.0"])
                ran.assert_called_once()


class CiProcessTreeProcTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux /proc test")
    def test_process_tree_zero_fork_and_mock_safe(self):
        child = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            tree = proc_tree.process_tree(os.getpid())
            pids = {pid for pid, _name in tree}
            self.assertIn(os.getpid(), pids)
            self.assertIn(child.pid, pids)
            fake = mock.Mock(stdout="9001 1 root\n9002 9001 leaf\n")
            with mock.patch.object(proc_tree.subprocess, "run", return_value=fake) as ran:
                self.assertEqual(sorted(proc_tree.process_tree(9001)), [(9001, "root"), (9002, "leaf")])
                ran.assert_called_once()
        finally:
            child.kill()
            child.wait()


class DefaultsGuardScandirTests(unittest.TestCase):
    def test_files_and_symlink_refusal(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "Packages" / "Demo" / "Sources" / "Demo"
            src.mkdir(parents=True)
            f1 = src / "A.swift"
            f1.write_text("let x = 1\n")
            tree = defaults_guard.Tree(None, root)
            self.assertEqual(tree.files("Packages/Demo/Sources"), ["Packages/Demo/Sources/Demo/A.swift"])
            os.symlink(f1, src / "BadLink.swift")
            with self.assertRaises(SystemExit):
                tree.files("Packages/Demo/Sources")


class CheckNoLlmScandirTests(unittest.TestCase):
    def test_candidate_files_prunes_tests_and_pycache(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gh_dir = root / (".git" + "hub")
            (gh_dir / "workflows").mkdir(parents=True)
            (gh_dir / "actions" / "a").mkdir(parents=True)
            (root / "scripts" / "ci" / "tests").mkdir(parents=True)
            (root / "scripts" / "ci" / "__pycache__").mkdir(parents=True)
            wf = gh_dir / "workflows" / "ci.yml"
            act = gh_dir / "actions" / "a" / "action.yml"
            keep = root / "scripts" / "ci" / "helper.py"
            skip_t = root / "scripts" / "ci" / "tests" / "helper_test.py"
            skip_p = root / "scripts" / "ci" / "test_helper.py"
            wf.write_text("name: ci\n")
            act.write_text("name: a\n")
            keep.write_text("print(1)\n")
            skip_t.write_text("print(2)\n")
            skip_p.write_text("print(3)\n")
            found = no_llm.candidate_files(root)
            self.assertEqual(found, sorted([wf, act, keep]))


class ReleaseProductDigestAndExtractTests(unittest.TestCase):
    def test_product_digest_and_bounded_copy_and_dev_extract(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "cmux.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            bin_p = app / "Contents" / "MacOS" / "cmux"
            bin_p.write_bytes(b"binary-bytes" * 100)
            os.symlink("MacOS/cmux", app / "Contents" / "link")
            d1 = release_reuse.product_digest(app)
            # Verify fallback path when Path.lstat is mocked produces identical digest.
            real_lstat = Path.lstat
            with mock.patch.object(Path, "lstat", autospec=True, side_effect=real_lstat):
                d2 = release_reuse.product_digest(app)
            self.assertEqual(d1, d2)

            src = io.BytesIO(b"abcdefghij")
            dst = io.BytesIO()
            self.assertEqual(release_reuse.bounded_copy(src, dst, 10), 10)
            self.assertEqual(dst.getvalue(), b"abcdefghij")
            with self.assertRaises(ValueError):
                release_reuse.bounded_copy(io.BytesIO(b"123456"), io.BytesIO(), 5)

            payload = os.urandom(2 * 1024 * 1024 + 77)
            bundle = root / "bundle.zip"
            with zipfile.ZipFile(bundle, "w") as zf:
                zf.writestr("app.tar.gz", payload)
            manifest = {
                "archive_name": "app.tar.gz",
                "archive_bytes": len(payload),
                "archive_sha256": hashlib.sha256(payload).hexdigest(),
            }
            out = dev_reuse.extract_verified(bundle, manifest, root / "out")
            self.assertEqual(dev_reuse.sha256_file(out), manifest["archive_sha256"])


class Wave146CiGateParallelTests(unittest.TestCase):
    def test_hourly_full_tier_overlaps_tip_runs_report_reds_compares_and_dispatches(self):
        import argparse
        import json
        import threading
        import hourly_full_tier as hft

        tip_sha = "f" * 40
        base_a = "a" * 40
        base_b = "b" * 40
        good_a = "1" * 40

        init_barrier = threading.Barrier(3, timeout=3.0)
        red_barrier = threading.Barrier(2, timeout=3.0)
        compare_barrier = threading.Barrier(2, timeout=3.0)
        dispatch_barrier = threading.Barrier(2, timeout=3.0)
        dispatched: list[str] = []
        created_issues: list[str] = []

        def fake_api(path, *, method="GET", fields=None, token=None):
            if path == "repos/manaflow-ai/cmux/commits/feat-cmux-next":
                init_barrier.wait()
                return {"sha": tip_sha}
            if "/actions/workflows/wf-a.yml/runs" in path:
                init_barrier.wait()
                return {"workflow_runs": [
                    {"id": 2, "status": "completed", "conclusion": "failure", "head_sha": base_a,
                     "created_at": "2026-12-29T02:00:00Z", "html_url": "https://example.invalid/2"},
                    {"id": 1, "status": "completed", "conclusion": "success", "head_sha": good_a,
                     "created_at": "2026-12-29T01:00:00Z", "html_url": "https://example.invalid/1"},
                ]}
            if "/actions/workflows/wf-b.yml/runs" in path:
                init_barrier.wait()
                return {"workflow_runs": [
                    {"id": 3, "status": "completed", "conclusion": "success", "head_sha": base_b,
                     "created_at": "2026-12-29T02:00:00Z", "html_url": "https://example.invalid/3"},
                ]}
            if f"/compare/{good_a}...{base_a}" in path:
                red_barrier.wait()
                return {"commits": [{"sha": base_a, "parents": [{"sha": good_a}],
                                     "commit": {"message": "feat: thing (#123)"}}]}
            if path.startswith("search/issues?q="):
                red_barrier.wait()
                return {"items": []}
            if path == "repos/manaflow-ai/cmux/issues" and method == "POST":
                created_issues.append(fields["title"])
                return {"number": 99}
            if f"/compare/{base_a}...{tip_sha}" in path:
                compare_barrier.wait()
                return {"files": [{"filename": "src/a.swift"}]}
            if f"/compare/{base_b}...{tip_sha}" in path:
                compare_barrier.wait()
                return {"files": [{"filename": "src/b.swift"}]}
            if path.endswith("/dispatches") and method == "POST":
                dispatch_barrier.wait()
                dispatched.append(path)
                return None
            raise AssertionError(f"unexpected api call: {method} {path}")

        with tempfile.TemporaryDirectory() as tmp:
            manifest_path = Path(tmp) / "hourly-full-tier.json"
            manifest_path.write_text(json.dumps({
                "workflows": {
                    "wf-a.yml": {"paths": ["src/a.swift"]},
                    "wf-b.yml": {"paths": ["src/b.swift"]},
                }
            }))
            args = argparse.Namespace(
                repo="manaflow-ai/cmux",
                branch="feat-cmux-next",
                manifest=str(manifest_path),
                dry_run=False,
            )
            with mock.patch("sys.stdout", io.StringIO()):
                rc = hft.run(args, api=fake_api)
        self.assertEqual(rc, 0)
        self.assertEqual(len(created_issues), 1)
        self.assertEqual(len(dispatched), 2)

    def test_reuse_package_results_recorded_passes_overlaps_artifacts_and_payloads(self):
        import threading
        import reuse_package_results as rpr

        art_barrier = threading.Barrier(2, timeout=3.0)
        pay_barrier = threading.Barrier(2, timeout=3.0)

        def fake_runs(branch):
            return [
                {"id": 100, "head_repository": {"full_name": "manaflow-ai/cmux"}},
                {"id": 99, "head_repository": {"full_name": "manaflow-ai/cmux"}},
                {"id": 98, "head_repository": {"full_name": "manaflow-ai/cmux"}},
                {"id": 97, "head_repository": {"full_name": "fork/cmux"}},
            ]

        def fake_artifacts(run_id):
            art_barrier.wait()
            return [{"id": run_id * 10, "name": f"{rpr.ARTIFACT_PREFIX}1", "expired": False}]

        def fake_payload(artifact_id):
            pay_barrier.wait()
            return {f"Pkg{artifact_id}": f"key-{artifact_id}"}

        passes = rpr.recorded_passes("manaflow-ai/cmux", "feat", 100, fake_runs, fake_artifacts, fake_payload)
        self.assertEqual(passes, {("Pkg990", "key-990"), ("Pkg980", "key-980")})

    def test_find_admitted_build_overlaps_job_pages_and_attempt_artifacts(self):
        import threading
        import find_admitted_build as fab

        page_barrier = threading.Barrier(2, timeout=3.0)
        art_barrier = threading.Barrier(2, timeout=3.0)
        fp = "deadbeef"

        def fake_api(path):
            if "workflows/ci.yml/runs" in path:
                return {"workflow_runs": [{
                    "id": 50,
                    "html_url": "https://example.invalid/runs/50",
                    "head_repository": {"full_name": "manaflow-ai/cmux"},
                }]}
            if "/runs/50/jobs?" in path:
                if "&page=1" in path:
                    return {
                        "total_count": 250,
                        "jobs": [{"name": "other", "status": "completed", "conclusion": "success", "run_attempt": 1}]
                        * fab.JOBS_PER_PAGE,
                    }
                if "&page=2" in path:
                    page_barrier.wait()
                    return {
                        "total_count": 250,
                        "jobs": [{"name": "macos / macOS compile admission", "status": "completed",
                                  "conclusion": "success", "run_attempt": 1}],
                    }
                if "&page=3" in path:
                    page_barrier.wait()
                    return {
                        "total_count": 250,
                        "jobs": [{"name": "macos / macOS compile admission", "status": "completed",
                                  "conclusion": "success", "run_attempt": 2}],
                    }
            if "/runs/50/artifacts?" in path:
                art_barrier.wait()
                return {"total_count": 1 if f"{fp}-2" in path else 0}
            raise AssertionError(f"unexpected path: {path}")

        url = fab.admitted_run(fake_api, "manaflow-ai/cmux", "feat", fp, 99)
        self.assertEqual(url, "https://example.invalid/runs/50")

    def test_auto_triage_overlaps_label_and_comment_writes(self):
        import threading
        import auto_triage as triage

        write_barrier = threading.Barrier(2, timeout=3.0)
        calls: list[tuple[str, str]] = []

        def fake_request(method, url, token, payload=None):
            write_barrier.wait()
            calls.append((method, url))
            return {}

        item = {"number": 42, "title": "crash on startup in terminal", "body": "steps to reproduce", "labels": []}
        with mock.patch.object(triage, "request", side_effect=fake_request), \
                mock.patch("sys.stdout", io.StringIO()):
            added = triage.apply_to_issue("manaflow-ai/cmux", "tok", item, comment=True, dry_run=False)
        self.assertTrue(added)
        self.assertEqual(len(calls), 2)
        self.assertTrue(any(u.endswith("/issues/42/labels") for _, u in calls))
        self.assertTrue(any(u.endswith("/issues/42/comments") for _, u in calls))


if __name__ == "__main__":
    unittest.main(verbosity=2)
