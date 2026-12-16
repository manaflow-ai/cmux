#!/usr/bin/env python3
"""An owned Mac takes a job only when its cores and RAM fit it (RFD 0106 step 9, packing the Macs).

live_owned_free() counted every online, not busy runner: a std mini's second runner counted idle while
the first ran a compile, though a 14-core, 48 GiB mini holds one (run 49894951019: every owned Mac full,
jobs placed on `mac-std` anyway). A runner now counts when its mini has the cores and GiB to spare.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import pr_runner_pool as pool  # noqa: E402

STD = "glaeda-std-xcode-26.6"
LIGHT = "glaeda-light"


def runner(name, busy=False, labels=(STD,)):
    return {"name": name, "status": "online", "busy": busy, "labels": [{"name": item} for item in labels]}


class MacFit(unittest.TestCase):
    def free(self, runners, label=STD):
        return pool.live_owned_free(runners, [label])[label]

    def test_the_second_runner_of_a_mini_running_a_compile_is_not_free(self):
        runners = [runner("mini-a-glaeda-1", busy=True), runner("mini-a-glaeda-2")]
        self.assertEqual(self.free(runners), 0)

    def test_an_empty_mini_takes_one_heavy_job(self):
        runners = [runner("mini-a-glaeda-1"), runner("mini-a-glaeda-2")]
        self.assertEqual(self.free(runners), 1)

    def test_a_mini_running_a_light_job_still_fits_a_light_one(self):
        light = (LIGHT,)
        runners = [runner("m-glaeda-1", True, light), runner("m-glaeda-2", False, light),
                   runner("m-glaeda-3", False, light)]
        self.assertEqual(self.free(runners, LIGHT), 2)

    def test_a_runner_alone_on_its_host_is_free(self):
        self.assertEqual(self.free([runner("some-box")]), 1)

    def test_idle_placement_spills_what_does_not_fit(self):
        runners = [runner("a-glaeda-1", busy=True), runner("a-glaeda-2"), runner("b-glaeda-1"), runner("b-glaeda-2")]
        self.assertEqual(pool.idle_placement(runners, STD, ["x", "y", "z"]), ("x",))


if __name__ == "__main__":
    unittest.main()
