"""The nightly, rescue and iOS scripts read and emit the plain owned labels (RFD 0185).

Leo, 2026-12-16: "GET RID OF THEM THE POINT OF GLAEDA IS NOT TO FUCK UP NAMING". A compile or a
nightly slot on mac-* was read as hosted (nightly_next_train_drive checked startswith("glaeda-"),
nightly_build_runner and owned_pool_rescue matched only glaeda-nightly-*-xcode-*), and the iOS
lanes asked for glaeda-ios-sim. Each now goes through the plain name first and reads the legacy one
until the drop.
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))

import ios_runner_pool  # noqa: E402
import nightly_build_runner  # noqa: E402
import nightly_next_train_drive as drive  # noqa: E402
import owned_pool_rescue  # noqa: E402


class PlainLabels(unittest.TestCase):
    def test_a_compile_refused_on_a_plain_owned_label_is_rerun(self) -> None:
        for label in ("mac-std", "mac-light", "mac-root-xl", "mac-nightly"):
            job = {"name": drive.GATE_JOB, "labels": [label], "conclusion": "failure", "steps": []}
            self.assertTrue(drive.refused_on_owned(job), label)
        hosted = {"name": drive.GATE_JOB, "labels": ["macos-15"], "conclusion": "failure", "steps": []}
        self.assertFalse(drive.refused_on_owned(hosted))

    def test_the_nightly_slot_has_its_plain_names(self) -> None:
        for label in ("mac-nightly", "mac-nightly-xl", "mac-nightly-light", "glaeda-nightly-std-xcode-26.6"):
            self.assertTrue(nightly_build_runner.owned_label(label), label)
            self.assertTrue(owned_pool_rescue.nightly_owned_label(label), label)
        self.assertFalse(nightly_build_runner.NIGHTLY_SLOT_LABEL.fullmatch("mac-nightly-std-extra"))

    def test_the_rescue_reads_plain_trusted_and_nightly_only(self) -> None:
        for label in ("mac-trusted-std", "mac-trusted-light", "mac-nightly-only", "mac-nightly-only-builder",
                      "glaeda-trusted-std-xcode-26.6", "glaeda-nightly-only-m4pro"):
            self.assertTrue(owned_pool_rescue.nightly_owned_label(label), label)
        self.assertFalse(owned_pool_rescue.nightly_owned_label("mac-std"))

    def test_ios_asks_for_mac_ios_sim_and_reads_both(self) -> None:
        self.assertEqual(ios_runner_pool.SIM_LABEL, "mac-ios-sim")
        route = ios_runner_pool.Route(label="mac-std", retry_label="macos-15", persistent=True)
        self.assertEqual(json.loads(route.runs_on), ["mac-std", "mac-ios-sim"])
        self.assertEqual(ios_runner_pool.sim_capacity('{"glaeda-ios-sim": 3}'), 3)
        self.assertEqual(ios_runner_pool.sim_capacity('{"mac-ios-sim": 5, "glaeda-ios-sim": 3}'), 5)
        self.assertEqual(ios_runner_pool.sim_capacity(""), 0)


if __name__ == "__main__":
    unittest.main()
