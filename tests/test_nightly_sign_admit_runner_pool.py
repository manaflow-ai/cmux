#!/usr/bin/env python3
"""The admit tool's runner-pool check (signer-service.md, migration step 2)."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import nightly_sign_admit as admit  # noqa: E402

TRUSTED = frozenset({"glaeda-trusted-next-signing"})


class RunnerPoolTest(unittest.TestCase):
    def test_off_without_labels(self) -> None:
        admit.check_runner_pool({"name": "j", "labels": ["anything"]}, frozenset())

    def test_trusted_label_passes(self) -> None:
        admit.check_runner_pool({"name": "j", "labels": ["self-hosted", "glaeda-trusted-next-signing"]}, TRUSTED)

    def test_pr_shared_label_refused(self) -> None:
        with self.assertRaises(admit.Refused):
            admit.check_runner_pool({"name": "j", "runner_name": "r", "labels": ["self-hosted", "mac-pr"]}, TRUSTED)

    def test_missing_labels_refused(self) -> None:
        for job in ({"name": "j"}, {"name": "j", "labels": None}, {"name": "j", "labels": []}):
            with self.assertRaises(admit.Refused):
                admit.check_runner_pool(job, TRUSTED)


if __name__ == "__main__":
    unittest.main()
