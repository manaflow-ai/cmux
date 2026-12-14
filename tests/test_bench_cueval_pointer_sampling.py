#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Display-free pointer evidence checks for evals/computer-use/cueval/tasks.py."""

from pathlib import Path
import sys
import threading
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "evals/computer-use"))

from cueval.tasks import PointerSampler, penv  # noqa: E402


class PointerEvidenceTests(unittest.TestCase):
    def sample(self, positions):
        sampler = PointerSampler(interval=0)
        values = iter(positions)
        remaining = len(positions)

        def read():
            nonlocal remaining
            value = next(values)
            remaining -= 1
            if remaining == 0:
                sampler._halt.set()
            if isinstance(value, Exception):
                raise value
            return value

        with patch.object(penv, "pointer_position", side_effect=read):
            sampler.start_and_wait(timeout=1)
            sampler.join(timeout=1)
            self.assertFalse(sampler.is_alive())
            return sampler.stop()

    def test_stationary_samples_are_readable(self):
        result = self.sample([(2, 3), (2, 3), (2, 3)])
        self.assertTrue(result["readable"])
        self.assertEqual(result["max_drift"], 0)
        self.assertEqual(result["samples"], 3)
        self.assertEqual(result["failed_reads"], 0)
        self.assertEqual(result["attempted_reads"], 3)
        self.assertTrue(result["sampler_stopped"])
        self.assertTrue(result["baseline_ready"])

    def test_failed_read_between_stationary_samples_invalidates_evidence(self):
        result = self.sample([(2, 3), None, (2, 3)])
        self.assertFalse(result["readable"])
        self.assertEqual(result["max_drift"], 0)
        self.assertEqual(result["samples"], 2)
        self.assertEqual(result["failed_reads"], 1)
        self.assertEqual(result["attempted_reads"], 3)

    def test_nonfinite_and_exception_reads_are_failures(self):
        result = self.sample([(0, 0), (float("nan"), 0), OSError("read failed"), (0, 0)])
        self.assertFalse(result["readable"])
        self.assertEqual(result["samples"], 2)
        self.assertEqual(result["failed_reads"], 2)
        self.assertEqual(result["attempted_reads"], 4)

    def test_drift_survives_return_to_origin(self):
        result = self.sample([(2, 3), (7, 5), (2, 3)])
        self.assertTrue(result["readable"])
        self.assertEqual(result["max_drift"], 7)

    def test_no_successful_reads_are_unreadable(self):
        result = self.sample([None, None])
        self.assertFalse(result["readable"])
        self.assertIsNone(result["max_drift"])
        self.assertEqual(result["samples"], 0)
        self.assertEqual(result["failed_reads"], 2)
        self.assertFalse(result["baseline_ready"])

    def test_failed_first_read_cannot_be_repaired_by_later_samples(self):
        result = self.sample([None, (1, 1), (1, 1)])
        self.assertFalse(result["baseline_ready"])
        self.assertFalse(result["readable"])
        self.assertEqual(result["samples"], 2)

    def test_start_wait_pins_the_pre_action_position(self):
        sampler = PointerSampler(interval=0)
        move = threading.Event()
        count = 0

        def read():
            nonlocal count
            count += 1
            if count == 1:
                return (0, 0)
            move.wait(timeout=1)
            sampler._halt.set()
            return (3, 4)

        with patch.object(penv, "pointer_position", side_effect=read):
            try:
                self.assertTrue(sampler.start_and_wait(timeout=1))
                move.set()
                sampler.join(timeout=1)
                result = sampler.stop()
                self.assertTrue(result["baseline_ready"])
                self.assertEqual(result["max_drift"], 7)
            finally:
                move.set()
                sampler.stop()

    def test_late_baseline_cannot_repair_a_start_timeout(self):
        sampler = PointerSampler(interval=0)
        release = threading.Event()
        count = 0

        def read():
            nonlocal count
            release.wait(timeout=1)
            count += 1
            if count == 2:
                sampler._halt.set()
            return (0, 0)

        with patch.object(penv, "pointer_position", side_effect=read):
            try:
                self.assertFalse(sampler.start_and_wait(timeout=0.01))
                release.set()
                sampler.join(timeout=1)
                result = sampler.stop()
                self.assertFalse(result["baseline_ready"])
                self.assertFalse(result["readable"])
                self.assertEqual(result["samples"], 2)
                self.assertEqual(result["max_drift"], 0)
            finally:
                release.set()
                sampler.stop()

    def test_blocked_reader_cannot_publish_partial_evidence(self):
        sampler = PointerSampler(interval=0)
        entered = threading.Event()
        release = threading.Event()

        def read():
            entered.set()
            release.wait(timeout=2)
            return (0, 0)

        with patch.object(penv, "pointer_position", side_effect=read):
            sampler.start()
            try:
                self.assertTrue(entered.wait(timeout=1))
                result = sampler.stop(timeout=0.01)
                self.assertFalse(result["readable"])
                self.assertFalse(result["sampler_stopped"])
                self.assertIsNone(result["max_drift"])
            finally:
                release.set()
                sampler.join(timeout=1)
            self.assertFalse(sampler.is_alive())


if __name__ == "__main__":
    unittest.main()
