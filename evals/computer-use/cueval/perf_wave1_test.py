# SPDX-License-Identifier: MIT
"""Parity and mock-safety tests for evals/computer-use Wave 1 optimizations."""
from __future__ import annotations

import base64
import importlib.util
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

if not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import incremental, metrics, platform_env, resource_bench, runner


def _load_macos_bench():
    p = Path(__file__).resolve().parents[1] / "public" / "macos_bench.py"
    spec = importlib.util.spec_from_file_location("cueval_w1_macos_bench", p)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["cueval_w1_macos_bench"] = mod
    spec.loader.exec_module(mod)
    return mod


class IncrementalDigestCacheTests(unittest.TestCase):
    def test_file_digest_cache_invalidates_on_edit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "sample.bin"
            f.write_bytes(b"hello world")
            d1 = incremental._file_digest(str(f))
            self.assertEqual(d1, incremental._file_digest(str(f)))
            f.write_bytes(b"hello world updated!")
            d2 = incremental._file_digest(str(f))
            self.assertNotEqual(d1, d2)
            f.unlink()
            self.assertEqual(incremental._file_digest(str(f)), "missing")


class MetricsImageFastPathTests(unittest.TestCase):
    def test_png_jpeg_webp_image_size_and_strip_images(self) -> None:
        png = b"\x89PNG\r\n\x1a\n" + b"\x00" * 8 + struct.pack(">II", 1280, 720) + b"\x00" * 4096
        png_b64 = base64.b64encode(png).decode()
        self.assertEqual(metrics.image_size(png_b64), (1280, 720))

        jpeg = b"\xff\xd8\xff\xe0\x00\x10" + b"\x00" * 14 + b"\xff\xc0\x00\x0b\x08" + struct.pack(">HH", 480, 640) + b"\x00" * 4096
        jpeg_b64 = base64.b64encode(jpeg).decode()
        self.assertEqual(metrics.image_size(jpeg_b64), (640, 480))

        webp = b"RIFF\x00\x00\x00\x00WEBPVP8X" + b"\x00" * 8 + (799).to_bytes(3, "little") + (599).to_bytes(3, "little") + b"\x00" * 1024
        webp_b64 = base64.b64encode(webp).decode()
        self.assertEqual(metrics.image_size(webp_b64), (800, 600))

        non_img = json.dumps({"type": "tool_result", "data": "not an image"})
        self.assertEqual(metrics.strip_images(non_img), non_img)

        img_line = json.dumps({"type": "image", "source": {"type": "base64", "data": png_b64}})
        stripped = json.loads(metrics.strip_images(img_line))
        self.assertEqual(stripped["source"]["data"], f"<{len(png_b64)} base64 bytes; 1280x720>")


class ProcfsAndPlatformEnvTests(unittest.TestCase):
    def test_resource_bench_raw_linux_stat_matches_self(self) -> None:
        if sys.platform.startswith("linux"):
            snap = resource_bench.read_snapshot({os.getpid()})
            self.assertIn(os.getpid(), snap)
            self.assertGreater(snap[os.getpid()]["rss_bytes"], 0)

    def test_platform_env_pids_mock_safety(self) -> None:
        fake = subprocess.CompletedProcess([], 0, stdout="111\n222\n", stderr="")
        with mock.patch.object(platform_env.subprocess, "run", return_value=fake) as mrun:
            self.assertEqual(platform_env._pids("python3"), {111, 222})
            mrun.assert_called_once()


class MacosBenchTasksTests(unittest.TestCase):
    def test_mab_and_mow_tasks_parity(self) -> None:
        mb = _load_macos_bench()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tasks/Safari").mkdir(parents=True)
            (root / "tasks/new_github").mkdir(parents=True)
            (root / "tasks/new_github/cli.json").write_text(json.dumps({"id": "c1", "related_apps": ["safari"], "instruction": "x"}), encoding="utf-8")
            (root / "tasks/Safari/ok.json").write_text(json.dumps({"id": "s1", "related_apps": ["safari"], "instruction": "open"}), encoding="utf-8")
            (root / "tasks/Safari/skip.json").write_text(json.dumps({"id": "s2", "related_apps": ["Keynote"], "instruction": "skip"}), encoding="utf-8")
            mabs = mb.mab_tasks(str(root))
            self.assertEqual([t["id"] for t in mabs], ["Safari/s1"])

            mow = root / "mow"
            (mow / "tasks/app").mkdir(parents=True)
            (mow / "tasks/app/good.json").write_text(json.dumps({"task": {"en": "open /Users/ec2-user/a"}}), encoding="utf-8")
            (mow / "tasks/app/bak.json").write_text(json.dumps({"task": {"en": "use ~/Benchmark_Backup"}}), encoding="utf-8")
            (mow / "tasks/app/pages.json").write_text(json.dumps({"task": {"en": "open Pages"}}), encoding="utf-8")
            mows = mb.mow_tasks(str(mow))
            self.assertEqual([t["id"] for t in mows], ["app/good"])
            self.assertIn(f"/Users/{mb.GUEST_USER}/a", mows[0]["raw"]["task"]["en"])


if __name__ == "__main__":
    unittest.main()
