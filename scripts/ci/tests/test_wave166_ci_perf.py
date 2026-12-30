#!/usr/bin/env python3
"""Deterministic concurrency, pooling, and single-pass tests for Wave 166 CI tooling optimizations."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import app_spend_mark  # noqa: E402
import path_filter_drift  # noqa: E402
import workflow_twins  # noqa: E402


def _load_nightly_source_audit():
    spec = importlib.util.spec_from_file_location(
        "nightly_source_audit_under_test",
        CI_DIR / "nightly-source-audit.py",
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class AppSpendMarkPoolTests(unittest.TestCase):
    def test_read_pool_uses_connection_pool_and_honors_custom_opener(self) -> None:
        body = json.dumps({"resources": {"core": {"limit": 5000, "used": 100, "remaining": 4900, "reset": 1700000000}}}).encode()
        pool_calls: list[str] = []
        with mock.patch.object(
            app_spend_mark._HTTP_POOL, "request",
            side_effect=lambda req, timeout, **kw: (pool_calls.append(req.full_url), (200, body, {}))[1],
        ):
            got = app_spend_mark.read_pool("tok")
        self.assertEqual(got, {"limit": 5000, "used": 100, "remaining": 4900, "reset": 1700000000})
        self.assertEqual(len(pool_calls), 1)

        opener_calls: list[str] = []

        def fake_opener(req, timeout=10.0):
            opener_calls.append(req.full_url)
            return contextlib.nullcontext(io.BytesIO(body))

        got2 = app_spend_mark.read_pool("tok", opener=fake_opener)
        self.assertEqual(got2, got)
        self.assertEqual(len(opener_calls), 1)


class NightlySourceAuditConcurrencyTests(unittest.TestCase):
    def test_audit_overlaps_commit_tree_and_index_verification(self) -> None:
        mod = _load_nightly_source_audit()
        sha = "a" * 40
        tree_oid = b"b" * 40
        blob_oid = b"c" * 40
        pack_digest = "d" * 40
        barrier = threading.Barrier(4, timeout=5)

        def fake_git(repo: Path, *args: str, input_bytes=None) -> bytes:
            if args[0] == "init":
                (repo / "objects" / "pack").mkdir(parents=True, exist_ok=True)
                return b""
            if args[0] == "index-pack":
                Path(args[3]).write_bytes(b"idx")
                return (pack_digest + "\n").encode("ascii")
            if args[0] in ("cat-file", "rev-parse", "ls-tree", "show-index"):
                barrier.wait()
                if args[0] == "cat-file":
                    return b"commit\n"
                if args[0] == "rev-parse":
                    return tree_oid + b"\n"
                if args[0] == "ls-tree":
                    return b"100644 blob " + blob_oid + b"\tREADME.md\0"
                return b"0 " + sha.encode("ascii") + b"\n1 " + tree_oid + b"\n2 " + blob_oid + b"\n"
            raise AssertionError(args)

        with tempfile.TemporaryDirectory() as tmp:
            store = Path(tmp) / "store"
            gen = store / "v1" / sha
            gen.mkdir(parents=True)
            (gen / "source.pack").write_bytes(b"PACK")
            (gen / "sha").write_text(sha + "\n")
            (gen / "sparse-checkout").write_bytes(b"/*\n!/cmux-next-ios/verify/\n")
            with mock.patch.object(mod, "git", side_effect=fake_git):
                result = mod.audit(store, sha)

        self.assertEqual(result["status"], "verified")
        self.assertEqual(result["required_objects"], 3)


class WorkflowTwinsPerformanceTests(unittest.TestCase):
    def test_twins_overlaps_workflow_listings_and_main_diffs_once(self) -> None:
        list_barrier = threading.Barrier(2, timeout=5)

        class FakeTree:
            def __init__(self, label: str, files: dict[str, str]):
                self.label = label
                self.files = files

            def workflows(self):
                list_barrier.wait()
                return sorted(self.files)

            def read(self, path: str):
                return self.files.get(path)

            def __str__(self):
                return self.label

        wf_a = "on: [push]\njobs:\n  build:\n    runs-on: ubuntu-latest\n"
        wf_b = "on: [push]\njobs:\n  build:\n    runs-on: cmux-linux\n"
        t1 = FakeTree("ours", {".github/workflows/a.yml": wf_a, ".github/workflows/b.yml": wf_a})
        t2 = FakeTree("theirs", {".github/workflows/a.yml": wf_b, ".github/workflows/b.yml": wf_b})
        found = workflow_twins.twins(t1, t2)
        self.assertEqual(sorted(found), [".github/workflows/a.yml", ".github/workflows/b.yml"])

        main_barrier = threading.Barrier(2, timeout=5)
        diff_calls = 0

        def fake_differing(_ours, _theirs):
            nonlocal diff_calls
            diff_calls += 1
            main_barrier.wait()
            return {}

        def fake_base():
            main_barrier.wait()
            return None

        with mock.patch.object(workflow_twins.sources, "Tree", return_value=mock.Mock(workflows=lambda: ["a.yml"])), \
             mock.patch.object(workflow_twins, "differing", side_effect=fake_differing), \
             mock.patch.object(workflow_twins, "pull_request_base", side_effect=fake_base), \
             mock.patch.object(workflow_twins, "known_drift", return_value=set()), \
             contextlib.redirect_stdout(io.StringIO()):
            rc = workflow_twins.main(["--other", "origin/main"])
        self.assertEqual(rc, 0)
        self.assertEqual(diff_calls, 1)


class PathFilterDriftConcurrencyTests(unittest.TestCase):
    def test_replay_areas_parallelizes_subprocesses_and_preserves_order(self) -> None:
        barrier = threading.Barrier(3, timeout=5)

        def fake_run(cmd, **_kwargs):
            barrier.wait()
            sha = cmd[-1]
            out = "Resolved areas: web=false\n" if sha in ("s1", "s3") else "Resolved areas: web=true\n"
            return subprocess.CompletedProcess(cmd, 0, out, "")

        commits = [("s1", ["docs/a.md"]), ("s2", ["web/app.ts"]), ("s3", ["docs/b.md"])]
        with mock.patch.object(path_filter_drift, "run_bounded", side_effect=fake_run):
            res = path_filter_drift.replay_areas(Path("."), commits, "paths", ["**"])
        self.assertEqual(res["admitted"], 3)
        self.assertEqual(res["no_area"], 2)
        self.assertEqual(res["no_area_shas"], ["s1", "s3"])


if __name__ == "__main__":
    unittest.main()
