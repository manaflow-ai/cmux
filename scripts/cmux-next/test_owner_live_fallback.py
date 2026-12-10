import os, sys, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import owner_live as live


class Fallback(unittest.TestCase):
    def test_a_coordinator_session_standing_in_is_a_fallback(self):
        self.assertTrue(live.is_fallback("holds owns=PL-daemon", "host/interim-coord-2"))
        self.assertTrue(live.is_fallback("no lane; the coordinator", "host/lane"))

    def test_a_lane_that_holds_the_tag_is_a_holder(self):
        self.assertFalse(live.is_fallback("holds owns=PL-daemon", "host/daemon-lane-3"))
        self.assertFalse(live.is_fallback("holds owns=PL-daemon"))


if __name__ == "__main__":
    unittest.main()
