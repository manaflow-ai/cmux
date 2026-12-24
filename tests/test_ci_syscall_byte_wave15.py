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



if __name__ == "__main__":
    unittest.main()
