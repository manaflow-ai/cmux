"""A queued fast-tier seed reserves its Mac label against pull request jobs.

The seed's queued job was once stuck behind cold PR jobs on the same runner. next_macos_cascade gives a reserved
label to no PR job. The queue janitor's side (counting the seed's queued job as reserved) is tested beside main's
janitor, the only copy that runs.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SMALL = "blacksmith-6vcpu-macos-26"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))


class FastTierSeedReservesItsLabel(unittest.TestCase):
    def test_a_held_label_goes_to_no_pull_request_job(self):
        import next_macos_cascade as cascade
        live, waiting = {cascade.LARGE: 0, SMALL: 0}, {SMALL: 1}
        self.assertEqual(cascade.cascade(["fast-tier"], live, waiting, reserved=(SMALL,))[SMALL], ())


if __name__ == "__main__":
    unittest.main()
