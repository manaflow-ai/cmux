#!/usr/bin/env python3
"""Unit tests for Wave 15 syscall and byte-level CI optimizations."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))

import compile_preflight  # noqa: E402
import display_suites  # noqa: E402
import dmg_image_digest  # noqa: E402
import macos_matrix_gate  # noqa: E402
import zig_package_mirror  # noqa: E402


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, CI / filename)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


warm_worker = _load("warm_verdict_worker_w15", "warm-verdict-worker.py")
dl_artifact = _load("download_run_artifact_w15", "download-run-artifact.py")


class DisplaySuitesWave15Tests(unittest.TestCase):
    def test_display_suites_prunes_build_and_skips_plain_swift(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages" / "Demo"
            pkg.mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift\n")
            (pkg / "Tests" / "DemoTests").mkdir(parents=True)
            (pkg / ".build" / "Tests" / "BadTests").mkdir(parents=True)
            (pkg / "Sources" / "Demo").mkdir(parents=True)
            (pkg / "Tests" / "DemoTests" / "Plain.swift").write_text("struct Plain { func test() {} }\n")
            (pkg / "Tests" / "DemoTests" / "Screen.swift").write_text(
                '@Suite(.enabled(if: NSScreen.main != nil, "needs a display"))\nstruct ScreenTests {}\n'
            )
            (pkg / ".build" / "Tests" / "BadTests" / "Ignored.swift").write_text(
                '@Suite(.enabled(if: NSScreen.main != nil, "needs a display"))\nstruct IgnoredTests {}\n'
            )
            self.assertEqual(display_suites.suites_in("struct NoTraits {}"), set())
            self.assertEqual(display_suites.display_suites(root), ["Packages/Demo DemoTests.ScreenTests"])


class WarmWorkerDiskWave15Tests(unittest.TestCase):
    def test_tree_apparent_bytes_matches_du_sb_and_mock_fallback(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp) / "tree"
            (d / "sub").mkdir(parents=True)
            f1 = d / "sub" / "a.bin"
            f1.write_bytes(b"a" * 4096)
            os.link(f1, d / "sub" / "a_link.bin")
            got = warm_worker._tree_apparent_bytes(d)
            self.assertEqual(got, 4096)

            worker = warm_worker.Worker(Path(tmp), "origin")
            with mock.patch.object(warm_worker.subprocess, "run") as m_run:
                m_run.return_value = subprocess.CompletedProcess(["du"], 0, "123\t/x\n", "")
                self.assertEqual(worker.disk(), {"target_bytes": 123, "tree_bytes": 123})
                self.assertEqual(m_run.call_count, 2)


class CompilePreflightAndDmgAndDownloadWave15Tests(unittest.TestCase):
    def test_artifact_manifest_and_dmg_digest_and_publish_extracted(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            web = root / "web"
            (web / "sub").mkdir(parents=True)
            (web / "sub" / "app.js").write_bytes(b"console.log(42);\n")
            (web / "cmux-web-artifact.json").write_text("{}\n")
            manifest = compile_preflight.artifact_manifest(web, "k1")
            self.assertEqual(
                manifest,
                {"source_key": "k1", "files": {"sub/app.js": hashlib.sha256(b"console.log(42);\n").hexdigest()}},
            )

            dmg = root / "app.dmg"
            data = b"0123456789abcdef" * 4096
            xml = b"<plist/>"
            koly = bytearray(512)
            koly[0:4] = b"koly"
            struct.pack_into(">I", koly, 8, 512)
            struct.pack_into(">QQQQ", koly, 24, 0, len(data), 0, 0)
            struct.pack_into(">QQ", koly, 216, len(data), len(xml))
            dmg.write_bytes(data + xml + bytes(koly))
            expected = hashlib.sha256(
                struct.pack(">4sQ", b"data", len(data)) + data
                + struct.pack(">4sQ", b"rsrc", 0)
                + struct.pack(">4sQ", b"xml", len(xml)) + xml
            ).hexdigest()
            self.assertEqual(dmg_image_digest.image_digest(str(dmg)), expected)

            staging = root / "staging"
            out = root / "out"
            (staging / "dir").mkdir(parents=True)
            (staging / "dir" / "file.txt").write_text("payload")
            os.symlink("file.txt", staging / "dir" / "link.txt")
            dl_artifact._publish_extracted(staging, out)
            self.assertEqual((out / "dir" / "file.txt").read_text(), "payload")
            self.assertEqual(os.readlink(out / "dir" / "link.txt"), "file.txt")


class MatrixZigAcpmuxWave15Tests(unittest.TestCase):
    def test_matrix_legs_zig_zons_and_acpmux_read_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            m = root / "matrix"
            (m / "attempt-2").mkdir(parents=True)
            (m / "attempt-10").mkdir(parents=True)
            (m / "attempt-2" / "matrix.json").write_text(json.dumps({"15": {"verdict": "FAIL"}}))
            (m / "attempt-10" / "matrix.json").write_text(json.dumps({"15": {"verdict": "PASS"}}))
            rows = macos_matrix_gate.last_rows(m, ["15", "16"])
            self.assertEqual(rows["15"]["verdict"], "PASS")
            self.assertEqual(rows["15"]["attempt"], "attempt-10")
            self.assertEqual(rows["16"]["verdict"], "NO-VERDICT")

            legs = root / "legs"
            (legs / "a" / "nested").mkdir(parents=True)
            (legs / "a" / "nested" / "leg.json").write_text(json.dumps({"major": "15", "verdict": "PASS"}))
            self.assertEqual(macos_matrix_gate.read_legs(legs), [{"major": "15", "verdict": "PASS"}])

            z = root / "zig"
            (z / "sub").mkdir(parents=True)
            (z / ".git").mkdir(parents=True)
            (z / "sub" / "build.zig.zon").write_text(".{}\n")
            (z / ".git" / "build.zig.zon").write_text(".{}\n")
            self.assertEqual(list(zig_package_mirror.zons(z)), [z / "sub" / "build.zig.zon"])


class Wave144ParallelReadoutAndTestFlightTests(unittest.TestCase):
    def test_ci_timing_readout_overlaps_jobs_pages_and_stats_fetch(self):
        import io
        import threading
        from contextlib import redirect_stdout
        import ci_timing_readout as ctr

        # 1. fetch_jobs fetches pages 2 and 3 concurrently when total_count > 100.
        page_barrier = threading.Barrier(2, timeout=5.0)

        def fake_get_pages(url: str, token=None, timeout=15):
            page = int(url.rsplit("page=", 1)[1])
            if page > 1:
                page_barrier.wait()
            count = 100 if page < 3 else 10
            start = (page - 1) * 100
            return {"total_count": 210, "jobs": [{"id": start + i, "name": f"j-{start + i}"} for i in range(count)]}

        with mock.patch.object(ctr, "get_json", side_effect=fake_get_pages):
            listed = ctr.fetch_jobs("https://api.github.com", "o/r", "1", "1", "tok")
        self.assertEqual([j["id"] for j in listed], list(range(210)))

        # 2. main() overlaps fetch_jobs and stats fetch concurrently.
        main_barrier = threading.Barrier(2, timeout=5.0)
        sample_job = {
            "name": "build", "runner_name": "GitHub Actions 1", "labels": ["ubuntu-24.04"],
            "conclusion": "success", "created_at": "2026-12-01T00:00:00Z",
            "started_at": "2026-12-01T00:00:10Z", "completed_at": "2026-12-01T00:01:10Z", "steps": [],
        }

        def fake_main_get(url: str, token=None, timeout=15):
            main_barrier.wait()
            if "stats.example" in url:
                return {"series": []}
            return {"total_count": 1, "jobs": [sample_job]}

        env = {
            "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "9", "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_EVENT_NAME": "pull_request", "GITHUB_REF_NAME": "lane/x", "GH_TOKEN": "tok",
            "CI_TIMING_STATS_URL": "https://stats.example/ci-timing.json",
        }
        out = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(ctr, "get_json", side_effect=fake_main_get), redirect_stdout(out):
            rc = ctr.main()
        self.assertEqual(rc, 0)
        self.assertIn("### CI timing", out.getvalue())

    def test_ios_cmux_testflight_pools_http_and_overlaps_stamp_and_distribute_reads(self):
        import datetime as dt
        import io
        import threading
        from contextlib import redirect_stdout
        import ios_cmux_testflight as tf

        # 1. Asc.call uses the keep-alive pool by default.
        with mock.patch.object(tf._ASC_POOL, "request", return_value=(200, b'{"data":[]}', {})) as pool_req:
            self.assertEqual(tf.Asc("tok").get("/v1/builds"), {"data": []})
        pool_req.assert_called_once()

        # 2. cmd_stamp overlaps initial 4 ASC calls and eligible train build calls concurrently.
        init_barrier = threading.Barrier(4, timeout=5.0)
        train_barrier = threading.Barrier(2, timeout=5.0)

        class FakeAsc:
            def get(self, path: str, **query: str) -> dict:
                if path == f"/v1/apps/{tf.APP_ID}":
                    init_barrier.wait()
                    return {"data": {"attributes": {"name": "cmux", "bundleId": tf.BUNDLE_ID}}}
                if path.endswith("/appStoreVersions"):
                    init_barrier.wait()
                    return {"data": [{"attributes": {"versionString": "1.0.0"}}]}
                if path == "/v1/preReleaseVersions":
                    init_barrier.wait()
                    return {"data": [{"attributes": {"version": "1.2.0"}}, {"attributes": {"version": "1.2.1"}}]}
                if path == "/v1/builds" and "sort" in query:
                    init_barrier.wait()
                    return {"data": [{"attributes": {"version": "20261205000000.1"}}]}
                if path == "/v1/builds" and "filter[preReleaseVersion.version]" in query:
                    train_barrier.wait()
                    v = query["filter[preReleaseVersion.version]"]
                    return {"data": [{"attributes": {"version": "20261205000000.1" if v == "1.2.1" else "20261204000000"}}]}
                raise AssertionError((path, query))

        with tempfile.TemporaryDirectory() as tmp:
            proj = Path(tmp) / "project.yml"
            proj.write_text("    MARKETING_VERSION: 1.0.0\n    AppStore:\n      MARKETING_VERSION: 1.0.0\n")
            gh_out = Path(tmp) / "out"
            out = io.StringIO()
            with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(gh_out)}, clear=False), redirect_stdout(out):
                rc = tf.cmd_stamp(proj, tf.APP_ID, asc=FakeAsc(),
                                  now=dt.datetime(2026, 12, 5, 3, 15, tzinfo=dt.timezone.utc))
            self.assertEqual(rc, 0)
            written = dict(line.split("=", 1) for line in gh_out.read_text().splitlines())
            self.assertEqual(written, {"marketing": "1.2.1", "build_number": "20261205031500.1"})

        # 3. cmd_distribute overlaps check_record and internal_group concurrently.
        dist_barrier = threading.Barrier(2, timeout=5.0)

        class FakeDistAsc:
            def get(self, path: str, **query: str) -> dict:
                if path == f"/v1/apps/{tf.APP_ID}":
                    dist_barrier.wait()
                    return {"data": {"attributes": {"name": "cmux", "bundleId": tf.BUNDLE_ID}}}
                if path.endswith("/betaGroups"):
                    dist_barrier.wait()
                    return {"data": [{"id": "g1", "attributes": {
                        "name": tf.GROUP, "isInternalGroup": True, "hasAccessToAllBuilds": True}}]}
                if path == "/v1/builds":
                    return {"data": [{"id": "b1", "attributes": {
                        "version": "20261205031500.1", "processingState": "VALID", "usesNonExemptEncryption": False}}]}
                if path == "/v1/builds/b1":
                    return {"data": {"attributes": {"usesNonExemptEncryption": False}}}
                if path == "/v1/builds/b1/buildBetaDetail":
                    return {"data": {"attributes": {"internalBuildState": "READY_FOR_BETA_TESTING",
                                                    "externalBuildState": "READY_FOR_BETA_SUBMISSION"}}}
                raise AssertionError((path, query))

            def call(self, *args, **kwargs):
                raise AssertionError((args, kwargs))

        with io.StringIO() as out, redirect_stdout(out):
            rc = tf.cmd_distribute(tf.APP_ID, "20261205031500.1", tf.GROUP, asc=FakeDistAsc(), sleep=lambda _: None)
        self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
