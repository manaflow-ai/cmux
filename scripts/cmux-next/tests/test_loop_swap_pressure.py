#!/usr/bin/env python3
"""Tests for loop.py macOS memory-pressure and dynamic-swap gating in swap_usage()."""
from __future__ import annotations

import importlib.util
import os
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop_swap_pressure", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def _run_map(answers: dict[str, str]):
    def _run(argv, **kwargs):
        key = argv[-1]
        if key in answers:
            return mock.Mock(returncode=0, stdout=answers[key])
        return mock.Mock(returncode=1, stdout="")
    return _run


class SwapPressureTests(unittest.TestCase):
    def test_macos_dynamic_swap_ratio_does_not_false_positive_at_normal_pressure(self):
        # macOS dynamic_pager allocates 1 GiB swap files with ~1 GiB headroom, so used/total > 0.75
        # whenever >=3 GiB of cold swap exists even with normal kernel memory pressure and plenty of free RAM.
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("LOOP_KEEP_WARM_SWAP_STOP_GB", None)
            normal_24g = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 9216.00M  used = 7950.56M  free = 1265.44M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "1\n",
            }), ram_total_gb=24.0)
            self.assertFalse(normal_24g["pressured"])
            self.assertEqual(normal_24g["pressure_level"], 1)
            self.assertEqual(normal_24g["stop_gb"], 12.0)

            normal_16g = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 3072.00M  used = 2365.44M  free = 706.56M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "1\n",
            }), ram_total_gb=16.0)
            self.assertFalse(normal_16g["pressured"])
            self.assertEqual(normal_16g["stop_gb"], 8.0)

    def test_kernel_memory_pressure_warn_and_critical_stop_keep_warm(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("LOOP_KEEP_WARM_SWAP_STOP_GB", None)
            warn_16g = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 4096.00M  used = 3270.75M  free = 825.25M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "2\n",
            }), ram_total_gb=16.0)
            self.assertTrue(warn_16g["pressured"])
            self.assertEqual(warn_16g["pressure_level"], 2)

            crit_zero_swap = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 0.00M  used = 0.00M  free = 0.00M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "4\n",
            }), ram_total_gb=24.0)
            self.assertTrue(crit_zero_swap["pressured"])
            self.assertEqual(crit_zero_swap["pressure_level"], 4)

    def test_absolute_swap_ceiling_stops_keep_warm_even_at_normal_pressure(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("LOOP_KEEP_WARM_SWAP_STOP_GB", None)
            high_16g = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 10240.00M  used = 8500.00M  free = 1740.00M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "1\n",
            }), ram_total_gb=16.0)
            self.assertTrue(high_16g["pressured"])

            high_24g = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 15360.00M  used = 14500.00M  free = 860.00M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "1\n",
            }), ram_total_gb=24.0)
            self.assertTrue(high_24g["pressured"])

    def test_env_override_controls_swap_stop_gb(self):
        with mock.patch.dict(os.environ, {"LOOP_KEEP_WARM_SWAP_STOP_GB": "6.0"}):
            over = loop.swap_usage(_run_map({
                "vm.swapusage": "total = 8192.00M  used = 6500.00M  free = 1692.00M  (encrypted)",
                "kern.memorystatus_vm_pressure_level": "1\n",
            }), ram_total_gb=24.0)
            self.assertTrue(over["pressured"])
            self.assertEqual(over["stop_gb"], 6.0)

    def test_invalid_or_nonpositive_env_override_falls_back_safely(self):
        for bad in ("", "abc", "0", "-1", "nan", "inf", "-inf"):
            with self.subTest(bad=bad), mock.patch.dict(os.environ, {"LOOP_KEEP_WARM_SWAP_STOP_GB": bad}):
                res = loop.swap_usage(_run_map({
                    "vm.swapusage": "total = 9216.00M  used = 7950.56M  free = 1265.44M  (encrypted)",
                    "kern.memorystatus_vm_pressure_level": "1\n",
                }), ram_total_gb=24.0)
                self.assertFalse(res["pressured"])
                self.assertEqual(res["stop_gb"], 12.0)

    def test_unread_sysctls_return_not_pressured(self):
        res = loop.swap_usage(_run_map({}), ram_total_gb=24.0)
        self.assertEqual(res, {"pressured": False})


if __name__ == "__main__":
    unittest.main()
