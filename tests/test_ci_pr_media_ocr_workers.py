#!/usr/bin/env python3
"""scripts/ci/pr_media_ocr_tesseract.py reads as many frames at once as the cores it holds, not its host's thread count.

A runner slot on a 192-thread host with a few cores of quota started 192 tesseracts; each frame ran past its timeout
and the nightly reel was held as unreadable (publish-nightly-reel, 2026-12-05)."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import pr_media_ocr_tesseract as ocr  # noqa: E402


class CgroupFixture(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix="cmux-pr-media-ocr-workers-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name) / "cgroup"
        self.unit = self.root / "system.slice" / "runner-w11.service"
        self.unit.mkdir(parents=True)
        self.self_cgroup = Path(temporary.name) / "self-cgroup"
        self.self_cgroup.write_text("0::/system.slice/runner-w11.service\n")

    def limit(self) -> float | None:
        return ocr.cgroup_cpu_limit(self.root, self.self_cgroup)


class CgroupCpuLimitTests(CgroupFixture):
    def test_no_cpu_max_anywhere_is_no_limit(self) -> None:
        self.assertIsNone(self.limit())

    def test_an_unlimited_cpu_max_is_no_limit(self) -> None:
        (self.unit / "cpu.max").write_text("max 100000\n")
        self.assertIsNone(self.limit())

    def test_the_unit_quota_is_read_in_cores(self) -> None:
        (self.unit / "cpu.max").write_text("400000 100000\n")
        self.assertEqual(self.limit(), 4.0)

    def test_a_tighter_parent_quota_wins(self) -> None:
        (self.unit / "cpu.max").write_text("800000 100000\n")
        (self.unit.parent / "cpu.max").write_text("200000 100000\n")
        self.assertEqual(self.limit(), 2.0)

    def test_an_unreadable_proc_cgroup_reads_the_root(self) -> None:
        self.self_cgroup.unlink()
        (self.root / "cpu.max").write_text("300000 100000\n")
        self.assertEqual(self.limit(), 3.0)


class WorkerCountTests(unittest.TestCase):
    def count(self, cores: int, limit: float | None, env: dict[str, str] | None = None) -> int:
        with mock.patch.object(ocr, "usable_cores", return_value=cores), \
                mock.patch.object(ocr, "cgroup_cpu_limit", return_value=limit):
            return ocr.worker_count(env or {})

    def test_a_192_thread_host_without_a_quota_reads_max_workers(self) -> None:
        self.assertEqual(self.count(192, None), ocr.MAX_WORKERS)

    def test_a_192_thread_host_with_a_4_core_quota_reads_4(self) -> None:
        self.assertEqual(self.count(192, 4.0), 4)

    def test_a_fractional_quota_reads_at_least_one(self) -> None:
        self.assertEqual(self.count(192, 0.5), 1)

    def test_a_small_machine_reads_its_cores(self) -> None:
        self.assertEqual(self.count(2, None), 2)

    def test_the_environment_overrides(self) -> None:
        self.assertEqual(self.count(192, 4.0, {"PR_MEDIA_OCR_WORKERS": "16"}), 16)

    def test_the_frame_pool_is_sized_by_worker_count(self) -> None:
        source = (ROOT / "scripts/ci/pr_media_ocr_tesseract.py").read_text()
        self.assertIn("ThreadPoolExecutor(max_workers=worker_count())", source)
        self.assertNotIn("os.cpu_count() or 1))", source.split("def main", 1)[1])


if __name__ == "__main__":
    unittest.main()
